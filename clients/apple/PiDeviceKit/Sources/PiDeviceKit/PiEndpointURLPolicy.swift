import Darwin
import Foundation

/// Host classification used consistently by `PiRuntime`'s fetch bridge, custom-endpoint
/// validation/probing, and destination labeling.
public enum PiEndpointHostClass: String, Sendable, Equatable, CaseIterable {
    /// `localhost`, IPv4 `127.0.0.0/8`, or IPv6 `::1`.
    case loopback
    /// Tailscale address literal: IPv4 `100.64.0.0/10` or IPv6 `fd7a:115c:a1e0::/48`.
    case tailscaleIP
    /// Tailscale MagicDNS FQDN (`*.ts.net`, `*.beta.tailscale.net`). Requires HTTPS.
    case tailscaleMagicDNS
    /// Private LAN IP literal: RFC 1918 (`10/8`, `172.16/12`, `192.168/16`) or IPv6 ULA (`fc00::/7` outside Tailscale).
    case rfc1918
    /// Link-local address literal (`169.254.0.0/16`, `fe80::/10`).
    case linkLocal
    /// Multicast DNS `.local` hostname.
    case dotLocal
    /// Unqualified single-label hostname (for example `mac-studio`).
    case unqualifiedName
    /// Any other public IP literal or DNS domain.
    case publicHost
}

/// Structured destination kind derived from a custom endpoint's host.
public enum PiEndpointDestinationKind: String, Sendable, Equatable {
    case network
    case cloud
}

/// Validated endpoint URL with its normalized host, host class, and destination kind.
public struct PiEndpointURLValidation: Sendable, Equatable {
    public let url: URL
    public let normalizedHost: String
    public let hostClass: PiEndpointHostClass
    public let destinationKind: PiEndpointDestinationKind

    public init(
        url: URL,
        normalizedHost: String,
        hostClass: PiEndpointHostClass,
        destinationKind: PiEndpointDestinationKind
    ) {
        self.url = url
        self.normalizedHost = normalizedHost
        self.hostClass = hostClass
        self.destinationKind = destinationKind
    }
}

/// User-facing validation error returned when an endpoint or fetch URL violates transport policy.
public struct PiEndpointURLFailure: Error, LocalizedError, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// One network interface address observed via `getifaddrs` (injectable for tests).
public struct PiNetworkInterfaceAddress: Sendable, Equatable {
    public let name: String
    public let address: String
    public let isUp: Bool

    public init(name: String, address: String, isUp: Bool = true) {
        self.name = name
        self.address = address
        self.isUp = isUp
    }
}

/// Single host classifier and transport policy shared across `PiDeviceKit` fetch bridge,
/// device-host endpoint validation/probing, and UI form validation.
///
/// Policy:
/// - `https://` is allowed to any valid host.
/// - Plain `http://` is allowed ONLY to loopback (`127.0.0.0/8`, `::1`, `localhost`) and
///   Tailscale address literals (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`).
/// - Plain `http://` to RFC 1918, link-local, `.local`, short names, MagicDNS `*.ts.net`,
///   and public hosts is refused with a clear message suggesting `https://` or Tailscale.
public enum PiEndpointURLPolicy {
    private static let tailscaleSuffixes = [".ts.net", ".beta.tailscale.net"]

    /// Lowercases, trims whitespace, strips IPv6 brackets, and drops trailing DNS dots.
    public static func normalizeHost(_ rawHost: String) -> String {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        return host
    }

    /// Classifies `rawHost` into one of the transport policy's host classes, or `nil` when empty/malformed.
    public static func classifyHost(_ rawHost: String) -> PiEndpointHostClass? {
        let host = normalizeHost(rawHost)
        guard !host.isEmpty else { return nil }

        // Reject whitespace, control characters, or percent-encoded/IPv6 zone-id hosts.
        if host.contains("%") || host.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) {
            return nil
        }

        if let ipv4 = parseIPv4(host) {
            return classifyIPv4(ipv4)
        }
        if let ipv6 = parseIPv6(host) {
            return classifyIPv6(ipv6)
        }
        // Any remaining colon means a malformed IPv6 literal or stray port.
        if host.contains(":") {
            return nil
        }
        if host == "localhost" {
            return .loopback
        }
        if tailscaleSuffixes.contains(where: { suffix in host.hasSuffix(suffix) && host.count > suffix.count }) {
            return .tailscaleMagicDNS
        }
        if host.hasSuffix(".local"), host.count > ".local".count {
            return .dotLocal
        }
        if !host.contains(".") {
            return .unqualifiedName
        }
        return .publicHost
    }

    /// True for Tailscale address literals (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`) and MagicDNS names (`*.ts.net`).
    public static func isTailscaleHost(_ rawHost: String) -> Bool {
        guard let hostClass = classifyHost(rawHost) else { return false }
        return hostClass == .tailscaleIP || hostClass == .tailscaleMagicDNS
    }

    /// Destination kind for a host class: `network` for Tailscale and loopback hosts, `cloud` otherwise.
    public static func destinationKind(for hostClass: PiEndpointHostClass) -> PiEndpointDestinationKind {
        switch hostClass {
        case .loopback, .tailscaleIP, .tailscaleMagicDNS:
            .network
        case .rfc1918, .linkLocal, .dotLocal, .unqualifiedName, .publicHost:
            .cloud
        }
    }

    /// Whether plain `http://` is permitted for `hostClass`.
    public static func allowsPlainHTTP(for hostClass: PiEndpointHostClass) -> Bool {
        switch hostClass {
        case .loopback, .tailscaleIP:
            true
        case .tailscaleMagicDNS, .rfc1918, .linkLocal, .dotLocal, .unqualifiedName, .publicHost:
            false
        }
    }

    /// Validates an endpoint or fetch URL string against the transport policy.
    public static func validate(urlString: String) -> Result<PiEndpointURLValidation, PiEndpointURLFailure> {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else {
            return .failure(PiEndpointURLFailure(
                "Enter a valid URL starting with https:// (or http:// for Tailscale IP addresses and localhost)."
            ))
        }
        return validate(url)
    }

    /// Validates a parsed `URL` against the transport policy.
    public static func validate(_ url: URL) -> Result<PiEndpointURLValidation, PiEndpointURLFailure> {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
            return .failure(PiEndpointURLFailure(
                "Enter a valid URL starting with https:// (or http:// for Tailscale IP addresses and localhost)."
            ))
        }
        guard scheme == "https" || scheme == "http" else {
            return .failure(PiEndpointURLFailure(
                "Only https:// URLs are allowed (or http:// for Tailscale IP addresses and localhost)."
            ))
        }
        if let encodedHost = url.host(percentEncoded: true), encodedHost.contains("%") {
            return .failure(PiEndpointURLFailure(
                "Enter a valid host name or IP address."
            ))
        }
        guard let rawHost = url.host(percentEncoded: false),
              let hostClass = classifyHost(rawHost) else {
            return .failure(PiEndpointURLFailure(
                "Enter a valid host name or IP address."
            ))
        }
        let host = normalizeHost(rawHost)
        if scheme == "http", !allowsPlainHTTP(for: hostClass) {
            return .failure(PiEndpointURLFailure(plainHTTPRefusalMessage(host: host, hostClass: hostClass)))
        }
        return .success(PiEndpointURLValidation(
            url: url,
            normalizedHost: host,
            hostClass: hostClass,
            destinationKind: destinationKind(for: hostClass)
        ))
    }

    /// Convenience predicate used by `PiRuntime`'s fetch bridge and redirect checks.
    public static func isAllowedFetchURL(_ url: URL) -> Bool {
        if case .success = validate(url) { return true }
        return false
    }

    /// Refusal message used when plain `http://` targets a Tailscale address literal without an
    /// active embedded tailnet proxy or system Tailscale `utun` interface.
    public static let tailscaleNotConnectedMessage = "Tailscale isn't connected"

    /// Reads the host's current IPv4 and IPv6 interface addresses via `getifaddrs`.
    public static func currentNetworkInterfaces() -> [PiNetworkInterfaceAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(first) }

        var result: [PiNetworkInterfaceAddress] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))

        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let addr = entry.pointee.ifa_addr else { continue }
            let family = Int32(addr.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            let isUp = (Int32(entry.pointee.ifa_flags) & IFF_UP) != 0

            let converted: UnsafePointer<CChar>?
            if family == AF_INET {
                var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                converted = inet_ntop(AF_INET, &sin, &buffer, socklen_t(buffer.count))
            } else {
                var sin6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                converted = inet_ntop(AF_INET6, &sin6, &buffer, socklen_t(buffer.count))
            }
            if let converted {
                result.append(PiNetworkInterfaceAddress(
                    name: name,
                    address: String(cString: converted),
                    isUp: isUp
                ))
            }
        }
        return result
    }

    /// True when an active `utun*` interface holds a Tailscale address matching `host`'s address
    /// family (`100.64.0.0/10` for IPv4 / IPv4-mapped targets, `fd7a:115c:a1e0::/48` for IPv6).
    public static func hasSystemTailscaleInterface(
        for host: String,
        interfaces: [PiNetworkInterfaceAddress] = currentNetworkInterfaces()
    ) -> Bool {
        let normalized = normalizeHost(host)
        let targetIsIPv6: Bool
        if parseIPv4(normalized) != nil {
            targetIsIPv6 = false
        } else if let v6 = parseIPv6(normalized) {
            let isIPv4Mapped = v6.count == 16
                && v6[0 ..< 10].allSatisfy { $0 == 0 }
                && v6[10] == 0xFF
                && v6[11] == 0xFF
            targetIsIPv6 = !isIPv4Mapped
        } else {
            return false
        }

        for iface in interfaces where iface.isUp && iface.name.hasPrefix("utun") {
            let addr = normalizeHost(iface.address)
            if targetIsIPv6 {
                if let bytes = parseIPv6(addr), isTailscaleIPv6(bytes) {
                    return true
                }
            } else {
                if let bytes = parseIPv4(addr), isTailscaleIPv4(bytes) {
                    return true
                }
            }
        }
        return false
    }

    /// Request-time guard against cellular/CGNAT `100.64.0.0/10` leakage: plain `http://` to a
    /// Tailscale address literal is allowed only when routed through Oppi's embedded tailnet proxy
    /// or when a system `utun` interface holds a Tailscale address for that family.
    /// Returns `nil` when allowed, or `"Tailscale isn't connected"` when refused.
    public static func verifyTailscaleTransport(
        for validation: PiEndpointURLValidation,
        routedOverEmbeddedTailnet: Bool,
        interfaces: () -> [PiNetworkInterfaceAddress] = currentNetworkInterfaces
    ) -> String? {
        guard validation.url.scheme?.lowercased() == "http",
              validation.hostClass == .tailscaleIP else {
            return nil
        }
        if routedOverEmbeddedTailnet {
            return nil
        }
        if hasSystemTailscaleInterface(for: validation.normalizedHost, interfaces: interfaces()) {
            return nil
        }
        return tailscaleNotConnectedMessage
    }

    private static func isTailscaleIPv4(_ bytes: (UInt8, UInt8, UInt8, UInt8)) -> Bool {
        bytes.0 == 100 && (bytes.1 & 0xC0) == 64
    }

    private static func isTailscaleIPv6(_ bytes: [UInt8]) -> Bool {
        bytes.count == 16
            && bytes[0] == 0xFD
            && bytes[1] == 0x7A
            && bytes[2] == 0x11
            && bytes[3] == 0x5C
            && bytes[4] == 0xA1
            && bytes[5] == 0xE0
    }

    private static func plainHTTPRefusalMessage(host: String, hostClass: PiEndpointHostClass) -> String {
        switch hostClass {
        case .tailscaleMagicDNS:
            "Plain HTTP is not allowed for MagicDNS names (\(host)). Use https:// (for example with tailscale serve) or a Tailscale IP address."
        case .rfc1918, .linkLocal, .dotLocal, .unqualifiedName:
            "Plain HTTP is not allowed for local network hosts (\(host)). Use https:// or connect over Tailscale."
        case .publicHost:
            "Plain HTTP is not allowed for \(host). Use https:// or connect over Tailscale."
        case .loopback, .tailscaleIP:
            "Plain HTTP is allowed for \(host)."
        }
    }

    // MARK: - IP Parsing

    private static func parseIPv4(_ host: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        var addr = in_addr()
        guard host.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 else {
            return nil
        }
        let value = UInt32(bigEndian: addr.s_addr)
        return (
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        )
    }

    private static func parseIPv6(_ host: String) -> [UInt8]? {
        var addr = in6_addr()
        guard host.withCString({ inet_pton(AF_INET6, $0, &addr) }) == 1 else {
            return nil
        }
        return withUnsafeBytes(of: &addr) { Array($0) }
    }

    private static func classifyIPv4(_ bytes: (UInt8, UInt8, UInt8, UInt8)) -> PiEndpointHostClass {
        let (b0, b1, _, _) = bytes
        if b0 == 127 {
            return .loopback
        }
        // Tailscale CGNAT range: 100.64.0.0/10 (100.64.0.0 - 100.127.255.255).
        if b0 == 100, (b1 & 0xC0) == 64 {
            return .tailscaleIP
        }
        // RFC 1918 private address space.
        if b0 == 10 || (b0 == 172 && b1 >= 16 && b1 <= 31) || (b0 == 192 && b1 == 168) {
            return .rfc1918
        }
        // IPv4 link-local: 169.254.0.0/16.
        if b0 == 169, b1 == 254 {
            return .linkLocal
        }
        return .publicHost
    }

    private static func classifyIPv6(_ bytes: [UInt8]) -> PiEndpointHostClass {
        guard bytes.count == 16 else { return .publicHost }

        // IPv4-mapped IPv6 ::ffff:a.b.c.d -> classify using the embedded IPv4 address.
        let isIPv4Mapped = bytes[0 ..< 10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
        if isIPv4Mapped {
            return classifyIPv4((bytes[12], bytes[13], bytes[14], bytes[15]))
        }

        // Loopback ::1.
        if bytes[0 ..< 15].allSatisfy({ $0 == 0 }), bytes[15] == 1 {
            return .loopback
        }

        // Tailscale IPv6 ULA prefix: fd7a:115c:a1e0::/48.
        if bytes[0] == 0xFD, bytes[1] == 0x7A, bytes[2] == 0x11, bytes[3] == 0x5C, bytes[4] == 0xA1, bytes[5] == 0xE0 {
            return .tailscaleIP
        }

        // IPv6 link-local: fe80::/10.
        if bytes[0] == 0xFE, (bytes[1] & 0xC0) == 0x80 {
            return .linkLocal
        }

        // Other IPv6 Unique Local Addresses: fc00::/7.
        if (bytes[0] & 0xFE) == 0xFC {
            return .rfc1918
        }

        return .publicHost
    }
}
