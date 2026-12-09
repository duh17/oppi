import Foundation
import Network
import Synchronization

/// Loopback SOCKS5 proxy of the embedded Tailscale node (TailscaleKit
/// `TailscaleNode.loopback()`). tsnet dials tailnet peers from it and resolves
/// MagicDNS names itself, so iOS needs no VPN.
struct TailnetSOCKSProxy: Equatable, Sendable {
    let host: String
    let port: UInt16
    /// Password for the fixed `tsnet` SOCKS user.
    let credential: String

    static let username = "tsnet"
}

/// Routes Oppi HTTPS/WSS to tailnet names (`TailnetHostMatch`) through the
/// embedded node while it is running. Transports read the route when they build
/// a URLSession, so `TailnetNodeController` asks the connection coordinator to
/// rebuild paired tailnet connections whenever the route appears, moves, goes
/// away, or the learned MagicDNS suffix changes.
enum TailnetTransportRoute {
    /// Whether `host` goes through the node's SOCKS route while it runs: a
    /// Tailscale name or one under the learned MagicDNS suffix. Callers that
    /// prepare, wait for, or rebuild that route ask this, so they agree with
    /// `Snapshot.forHost`.
    static func routes(host: String) -> Bool {
        TailnetHostMatch.current.contains(host)
    }

    /// The route one host's connection applies, shared across its HTTP and
    /// all its streams. The proxy and generation are read atomically; the match
    /// domains and failover follow from the host:
    /// - A Tailscale name (`TailnetHostMatch.tailscaleSuffixes`) may fail over,
    ///   so a system Tailscale VPN stays usable when the embedded node's
    ///   loopback listener is gone.
    /// - A name under the learned suffix (a Headscale `base_domain`) never
    ///   fails over: while the proxy is published it never reaches the device's
    ///   own resolver or network, where 100.64.0.0/10 may be another tailnet's
    ///   or a carrier's.
    ///
    /// With no proxy published (node off or failed) every host is `.direct`,
    /// as before: a disabled or failed node never blocks system routing.
    struct Snapshot: Sendable, Equatable {
        let proxy: TailnetSOCKSProxy?
        let generation: UInt64
        /// The names the proxy carries; empty exactly when `proxy` is nil.
        let matchDomains: [String]
        let allowFailover: Bool

        private init(proxy: TailnetSOCKSProxy?, generation: UInt64, matchDomains: [String], allowFailover: Bool) {
            self.proxy = proxy
            self.generation = generation
            self.matchDomains = matchDomains
            self.allowFailover = allowFailover
        }

        static let direct = Self(proxy: nil, generation: 0, matchDomains: [], allowFailover: true)

        /// The route for `host` under the published proxy and the learned suffix.
        static func forHost(_ host: String?) -> Self {
            let (proxy, generation) = published.withLock { ($0.proxy, $0.generation) }
            return forHost(host, proxy: proxy, generation: generation, match: .current)
        }

        static func forHost(
            _ host: String?,
            proxy: TailnetSOCKSProxy?,
            generation: UInt64,
            match: TailnetHostMatch
        ) -> Self {
            guard let host, let proxy else { return .direct }
            if TailnetHostMatch.isTailscaleName(host) {
                return Self(
                    proxy: proxy,
                    generation: generation,
                    matchDomains: TailnetHostMatch.tailscaleSuffixes,
                    allowFailover: true
                )
            }
            guard let learnedSuffix = match.learnedSuffix, match.contains(host) else { return .direct }
            return Self(proxy: proxy, generation: generation, matchDomains: [learnedSuffix], allowFailover: false)
        }
    }

    private struct Published {
        var proxy: TailnetSOCKSProxy?
        var generation: UInt64
    }

    private static let published = Mutex(Published(proxy: nil, generation: 0))

    static var proxy: TailnetSOCKSProxy? {
        published.withLock { $0.proxy }
    }

    static var generation: UInt64 {
        published.withLock { $0.generation }
    }

    static func publish(_ proxy: TailnetSOCKSProxy?, generation: UInt64 = 0) {
        published.withLock { $0 = Published(proxy: proxy, generation: proxy == nil ? 0 : generation) }
    }

    /// Adds `route`'s SOCKS5 proxy, scoped to its match domains; LAN IPs and
    /// public hosts stay direct.
    static func apply(to configuration: URLSessionConfiguration, route: Snapshot) {
        guard let socks = socksConfiguration(route) else { return }
        configuration.proxyConfigurations = [socks]
    }

    /// Routes `configuration` through `proxy` for every destination, with no
    /// failover (`everyHostConfiguration`): for a Rex probe of the node's own
    /// peers, whose names may be a Headscale tailnet's.
    static func applyToEveryHost(_ configuration: URLSessionConfiguration, proxy: TailnetSOCKSProxy?) {
        guard let socks = everyHostConfiguration(proxy) else { return }
        configuration.proxyConfigurations = [socks]
    }

    /// The same route for a Network framework connection (Rex's WebSockets
    /// over Tailscale, which frame themselves): every destination goes through
    /// the node while it runs, as for `applyToEveryHost`. Without the node the
    /// connection uses the device's own network, a Tailscale VPN's included.
    static func applyToEveryHost(_ parameters: NWParameters, proxy: TailnetSOCKSProxy?) {
        guard let socks = everyHostConfiguration(proxy) else { return }
        let context = NWParameters.PrivacyContext(description: "Tailnet")
        context.proxyConfigurations = [socks]
        parameters.setPrivacyContext(context)
    }

    /// One proxy entry for one host's route: its match domains and failover.
    static func socksConfiguration(_ route: Snapshot) -> ProxyConfiguration? {
        guard var socks = everyHostConfiguration(route.proxy) else { return nil }
        socks.matchDomains = route.matchDomains
        socks.allowFailover = route.allowFailover
        return socks
    }

    /// Every destination, never failing over to the device's own network (Rex,
    /// which may speak plain HTTP that only WireGuard encrypts): should the
    /// node's proxy go away mid-connection, the connection fails instead of
    /// reaching whatever answers that address on Wi-Fi or cellular (carriers
    /// use 100.64.0.0/10 too).
    static func everyHostConfiguration(_ proxy: TailnetSOCKSProxy?) -> ProxyConfiguration? {
        guard let proxy, let port = NWEndpoint.Port(rawValue: proxy.port) else { return nil }
        var socks = ProxyConfiguration(
            socksv5Proxy: .hostPort(host: NWEndpoint.Host(proxy.host), port: port)
        )
        socks.applyCredential(username: TailnetSOCKSProxy.username, password: proxy.credential)
        socks.allowFailover = false
        return socks
    }

    /// `URLSessionConfiguration.default` routed for Oppi server transports.
    ///
    /// Oppi server traffic never touches an HTTP cache. A disk `URLCache` would
    /// store response bodies and the `Authorization: Bearer` request header in
    /// `Library/Caches/<bundle>/Cache.db`. Every API call already passes
    /// `.reloadIgnoringLocalCacheData`, and the app keeps its own ETag state, so
    /// nothing reads these rows back.
    static func defaultSessionConfiguration(route: Snapshot) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        apply(to: configuration, route: route)
        return configuration
    }
}
