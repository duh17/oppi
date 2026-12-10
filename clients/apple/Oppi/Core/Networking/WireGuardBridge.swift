// TailscaleKit has no Mac Catalyst build, so neither does the bridge.
#if !targetEnvironment(macCatalyst)
import Darwin
import Foundation
import TailscaleKit

/// Plain WireGuard tunnels built into TailscaleKit's Go runtime
/// (`tailscale_wg_*`, added by `scripts/tailscalekit-wireguard.go`).
///
/// A tunnel is a userspace wireguard-go device on its own netstack, separate
/// from the tailnet node. Apps reach it through a loopback SOCKS5 proxy or
/// `dial`; both take IP-literal destinations only (no DNS in the tunnel). The
/// tunnel ends with the process.
enum WireGuardBridge {
    /// The JSON `tailscale_wg_start` takes. Keys are base64, as in wg-quick.
    struct Config: Encodable, Sendable {
        struct Peer: Encodable, Sendable {
            var publicKey: String
            var presharedKey: String?
            /// `host:port`; a host name is resolved once when the tunnel starts.
            var endpoint: String?
            var allowedIPs: [String]
            /// Seconds; nil or 0 is off.
            var persistentKeepalive: Int?

            enum CodingKeys: String, CodingKey {
                case publicKey = "public_key"
                case presharedKey = "preshared_key"
                case endpoint
                case allowedIPs = "allowed_ips"
                case persistentKeepalive = "persistent_keepalive"
            }
        }

        var privateKey: String
        /// CIDRs or bare IPs (wg-quick `Address`).
        var addresses: [String]
        /// nil means 1420.
        var mtu: Int?
        var peers: [Peer]

        enum CodingKeys: String, CodingKey {
            case privateKey = "private_key"
            case addresses
            case mtu
            case peers
        }
    }

    struct Failure: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    static func start(_ config: Config) throws -> WireGuardTunnel {
        let json = try String(decoding: JSONEncoder().encode(config), as: UTF8.self)
        var addr = [CChar](repeating: 0, count: 64)
        var cred = [CChar](repeating: 0, count: 33)
        var err = [CChar](repeating: 0, count: 512)
        let handle = tailscale_wg_start(json, &addr, addr.count, &cred, &err, err.count)
        guard handle > 0 else { throw Failure(message: message(err, fallback: "WireGuard could not start.")) }
        let address = string(addr)
        guard let colon = address.lastIndex(of: ":"),
              let port = UInt16(address[address.index(after: colon)...]) else {
            _ = tailscale_wg_stop(handle)
            throw Failure(message: "WireGuard returned an invalid proxy address.")
        }
        // The SOCKS user is fixed, as for the tailnet proxy.
        return WireGuardTunnel(
            handle: handle,
            proxy: TunnelSOCKSProxy(host: String(address[..<colon]), port: port, username: "tsnet", credential: string(cred))
        )
    }

    /// Opens a TCP connection through the tunnel and returns a socket the
    /// caller owns. Blocks with no deadline; bound it with `BlockingSocketDial`.
    static func dial(_ tunnel: WireGuardTunnel, host: String, port: UInt16) throws -> Int32 {
        let address = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        var conn: Int32 = -1
        var err = [CChar](repeating: 0, count: 512)
        let rc = tailscale_wg_dial(tunnel.handle, address, &conn, &err, err.count)
        guard rc == 0 else {
            throw Failure(message: rc == EBADF ? "The WireGuard tunnel is not running." : message(err, fallback: "WireGuard connection failed."))
        }
        return conn
    }

    /// Stops the tunnel: its proxy port closes and its connections end.
    static func stop(_ tunnel: WireGuardTunnel) {
        _ = tailscale_wg_stop(tunnel.handle)
    }

    /// Whether the tunnel's loopback proxy still accepts a TCP connection
    /// within `timeout`. A loopback connect normally answers at once (accepted,
    /// or refused once iOS has reclaimed the listener); a non-blocking connect
    /// plus `poll` keeps a stuck listener with a full backlog from blocking
    /// route setup for the system TCP timeout.
    static func isListening(_ tunnel: WireGuardTunnel, timeout: Duration = .milliseconds(250)) -> Bool {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(tunnel.proxy.host, String(tunnel.proxy.port), &hints, &result) == 0,
              let info = result?.pointee else { return false }
        defer { freeaddrinfo(result) }
        let fd = Darwin.socket(info.ai_family, info.ai_socktype, info.ai_protocol)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return false }
        if Darwin.connect(fd, info.ai_addr, info.ai_addrlen) == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        while true {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return false }
            let milliseconds = max(
                1,
                Int(remaining.components.seconds * 1_000 + remaining.components.attoseconds / 1_000_000_000_000_000)
            )
            let ready = Darwin.poll(&descriptor, 1, Int32(min(milliseconds, Int(Int32.max))))
            if ready > 0 { break }
            if ready == 0 || errno != EINTR { return false }
        }
        var failure: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &size) == 0 && failure == 0
    }

    private static func string(_ buffer: [CChar]) -> String {
        String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func message(_ buffer: [CChar], fallback: String) -> String {
        let text = string(buffer).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? fallback : text
    }
}

extension WireGuardBridge.Config {
    /// The bridge's form of a stored profile's configuration.
    init(_ configuration: WireGuardConfiguration) {
        self.init(
            privateKey: configuration.privateKey.base64,
            addresses: configuration.addresses.map(\.description),
            mtu: configuration.mtu,
            peers: configuration.peers.map { peer in
                Peer(
                    publicKey: peer.publicKey.base64,
                    presharedKey: peer.presharedKey?.base64,
                    endpoint: peer.endpoint.description,
                    allowedIPs: peer.allowedIPs.map(\.description),
                    persistentKeepalive: peer.persistentKeepalive
                )
            }
        )
    }
}

extension WireGuardTunnelController.Bridge {
    /// TailscaleKit's tunnels. Start and stop are blocking C calls (a start may
    /// resolve a peer's endpoint name), so they run off the main actor.
    static let live = Self(
        start: { configuration in
            try await Task.detached { try WireGuardBridge.start(WireGuardBridge.Config(configuration)) }.value
        },
        stop: { tunnel in
            await Task.detached { WireGuardBridge.stop(tunnel) }.value
        },
        isListening: { tunnel in
            await Task.detached { WireGuardBridge.isListening(tunnel) }.value
        }
    )
}
#else
extension WireGuardTunnelController.Bridge {
    /// The Mac has no TailscaleKit, so no tunnel: a bound server fails closed.
    static let live = Self(
        start: { _ in throw WireGuardRouteError.unsupported },
        stop: { _ in },
        isListening: { _ in false }
    )
}
#endif
