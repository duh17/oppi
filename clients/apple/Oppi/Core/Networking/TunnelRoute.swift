import Foundation
import Network
import Synchronization

/// An in-app tunnel that publishes a loopback SOCKS5 proxy for Oppi's own
/// connections. Each provider publishes its proxy and generation on its own.
enum TunnelProviderID: String, Sendable, Hashable {
    /// The embedded Tailscale node (`TailnetNodeController`). It routes by host
    /// name (`TailnetHostMatch`).
    case tailnet
}

/// A provider's loopback SOCKS5 proxy. The tunnel dials its peers from it and
/// resolves their names itself, so iOS needs no VPN.
struct TunnelSOCKSProxy: Equatable, Sendable {
    let host: String
    let port: UInt16
    let username: String
    let credential: String
}

/// Routes Oppi HTTPS/WSS through an in-app tunnel's SOCKS proxy while that
/// tunnel runs. Transports read the route when they build a URLSession, so the
/// provider asks the connection coordinator to rebuild the connections it
/// carries whenever its route appears, moves, goes away, or (tailnet) the
/// learned MagicDNS suffix changes.
enum TunnelRoute {
    /// Whether `host` goes through the tailnet provider's route while it runs:
    /// a Tailscale name or one under the learned MagicDNS suffix. Callers that
    /// prepare, wait for, or rebuild that route ask this, so they agree with
    /// `Snapshot.forHost`.
    static func routes(host: String) -> Bool {
        TailnetHostMatch.current.contains(host)
    }

    /// The route one host's connection applies, shared across its HTTP and
    /// all its streams: the provider whose proxy it holds, that proxy and its
    /// generation (read atomically), its match domains and failover. For the
    /// tailnet provider the last two follow from the host:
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
        /// Whose proxy this route holds; nil exactly when `proxy` is nil.
        let provider: TunnelProviderID?
        let proxy: TunnelSOCKSProxy?
        let generation: UInt64
        /// The names the proxy carries; empty exactly when `proxy` is nil.
        let matchDomains: [String]
        let allowFailover: Bool

        private init(
            provider: TunnelProviderID?,
            proxy: TunnelSOCKSProxy?,
            generation: UInt64,
            matchDomains: [String],
            allowFailover: Bool
        ) {
            self.provider = provider
            self.proxy = proxy
            self.generation = generation
            self.matchDomains = matchDomains
            self.allowFailover = allowFailover
        }

        static let direct = Self(provider: nil, proxy: nil, generation: 0, matchDomains: [], allowFailover: true)

        /// The route for `host` under the tailnet's published proxy and the
        /// learned suffix.
        static func forHost(_ host: String?) -> Self {
            let published = TunnelRoute.publication(for: .tailnet)
            return forHost(host, proxy: published?.proxy, generation: published?.generation ?? 0, match: .current)
        }

        static func forHost(
            _ host: String?,
            proxy: TunnelSOCKSProxy?,
            generation: UInt64,
            match: TailnetHostMatch
        ) -> Self {
            guard let host, let proxy else { return .direct }
            if TailnetHostMatch.isTailscaleName(host) {
                return Self(
                    provider: .tailnet,
                    proxy: proxy,
                    generation: generation,
                    matchDomains: TailnetHostMatch.tailscaleSuffixes,
                    allowFailover: true
                )
            }
            guard let learnedSuffix = match.learnedSuffix, match.contains(host) else { return .direct }
            return Self(
                provider: .tailnet,
                proxy: proxy,
                generation: generation,
                matchDomains: [learnedSuffix],
                allowFailover: false
            )
        }
    }

    /// One provider's published proxy and the generation it was published at.
    struct Publication: Sendable, Equatable {
        let proxy: TunnelSOCKSProxy
        let generation: UInt64
    }

    private static let published = Mutex<[TunnelProviderID: Publication]>([:])

    static func publication(for provider: TunnelProviderID) -> Publication? {
        published.withLock { $0[provider] }
    }

    static func proxy(for provider: TunnelProviderID) -> TunnelSOCKSProxy? {
        publication(for: provider)?.proxy
    }

    /// 0 while `provider` publishes no proxy.
    static func generation(for provider: TunnelProviderID) -> UInt64 {
        publication(for: provider)?.generation ?? 0
    }

    /// Publishes `provider`'s proxy at `generation`, or withdraws it when nil.
    static func publish(_ proxy: TunnelSOCKSProxy?, generation: UInt64 = 0, for provider: TunnelProviderID) {
        published.withLock { $0[provider] = proxy.map { Publication(proxy: $0, generation: generation) } }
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
    static func applyToEveryHost(_ configuration: URLSessionConfiguration, proxy: TunnelSOCKSProxy?) {
        guard let socks = everyHostConfiguration(proxy) else { return }
        configuration.proxyConfigurations = [socks]
    }

    /// The same route for a Network framework connection (Rex's WebSockets
    /// over Tailscale, which frame themselves): every destination goes through
    /// the node while it runs, as for `applyToEveryHost`. Without the node the
    /// connection uses the device's own network, a Tailscale VPN's included.
    static func applyToEveryHost(_ parameters: NWParameters, proxy: TunnelSOCKSProxy?) {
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
    /// tunnel's proxy go away mid-connection, the connection fails instead of
    /// reaching whatever answers that address on Wi-Fi or cellular (carriers
    /// use 100.64.0.0/10 too).
    static func everyHostConfiguration(_ proxy: TunnelSOCKSProxy?) -> ProxyConfiguration? {
        guard let proxy, let port = NWEndpoint.Port(rawValue: proxy.port) else { return nil }
        var socks = ProxyConfiguration(
            socksv5Proxy: .hostPort(host: NWEndpoint.Host(proxy.host), port: port)
        )
        socks.applyCredential(username: proxy.username, password: proxy.credential)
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
