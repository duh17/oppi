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

    /// A running tunnel and its loopback SOCKS5 proxy.
    struct Tunnel: Equatable, Sendable {
        let handle: Int32
        let proxyHost: String
        let proxyPort: UInt16
        /// Password for the fixed `tsnet` SOCKS user, as for the tailnet proxy.
        let proxyCredential: String

        static let proxyUsername = "tsnet"
    }

    struct Failure: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    static func start(_ config: Config) throws -> Tunnel {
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
        return Tunnel(
            handle: handle,
            proxyHost: String(address[..<colon]),
            proxyPort: port,
            proxyCredential: string(cred)
        )
    }

    /// Opens a TCP connection through the tunnel and returns a socket the
    /// caller owns. Blocks with no deadline; bound it with `BlockingSocketDial`.
    static func dial(_ tunnel: Tunnel, host: String, port: UInt16) throws -> Int32 {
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
    static func stop(_ tunnel: Tunnel) {
        _ = tailscale_wg_stop(tunnel.handle)
    }

    private static func string(_ buffer: [CChar]) -> String {
        String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func message(_ buffer: [CChar], fallback: String) -> String {
        let text = string(buffer).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? fallback : text
    }
}
#endif
