import Foundation
import Network
import Synchronization

/// An in-app tunnel that publishes a loopback SOCKS5 proxy for Oppi's own
/// connections. Each provider publishes its proxy and generation on its own.
enum TunnelProviderID: Sendable, Hashable {
    /// The embedded Tailscale node (`TailnetNodeController`). It routes by host
    /// name (`TailnetHostMatch`).
    case tailnet
    /// One WireGuard profile's tunnel (`WireGuardTunnelController`). It routes
    /// the hosts of the servers bound to that profile
    /// (`PairedServer.wireGuardProfileId`).
    case wireGuard(profileId: String)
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
    /// a Tailscale name or one under the learned MagicDNS suffix, unless a
    /// paired server binds it to WireGuard. Callers that prepare, wait for, or
    /// rebuild that route ask this, so they agree with `Snapshot.forHost`.
    static func routes(host: String) -> Bool {
        wireGuardProfileId(forHost: host) == nil && TailnetHostMatch.current.contains(host)
    }

    // MARK: - WireGuard bindings

    /// Host (`bindingKey`) → the WireGuard profile its paired server is bound to.
    /// `ServerStore` keeps it in step with its servers, so every transport that
    /// builds a session for such a host, wherever it is built, routes through
    /// that profile's tunnel or nowhere.
    private static let wireGuardHosts = Mutex<[String: String]>([:])

    /// One spelling per host, so a paired host and a URL's host agree: brackets
    /// stripped (`PairedServer.host` keeps `[fd00::1]`, `URL.host` gives
    /// `fd00::1`), lowercased, and IP literals in their canonical form.
    static func bindingKey(forHost host: String) -> String {
        var key = host.lowercased()
        if key.hasPrefix("["), key.hasSuffix("]") { key = String(key.dropFirst().dropLast()) }
        var v4 = in_addr()
        var v6 = in6_addr()
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let canonical = if inet_pton(AF_INET, key, &v4) == 1 {
            inet_ntop(AF_INET, &v4, &text, socklen_t(text.count)) != nil
        } else if inet_pton(AF_INET6, key, &v6) == 1 {
            inet_ntop(AF_INET6, &v6, &text, socklen_t(text.count)) != nil
        } else { false }
        guard canonical else { return key }
        return String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// The WireGuard profile `host` is bound to, if any.
    static func wireGuardProfileId(forHost host: String) -> String? {
        let key = bindingKey(forHost: host)
        return wireGuardHosts.withLock { $0[key] }
    }

    /// Applies one store's change of bindings: `removed` hosts are dropped only
    /// while they still name the profile they were bound to, so stores that
    /// bind other hosts are left alone.
    static func updateWireGuardBindings(removed: [String: String], added: [String: String]) {
        wireGuardHosts.withLock { table in
            for (host, profileId) in removed where table[bindingKey(forHost: host)] == profileId {
                table[bindingKey(forHost: host)] = nil
            }
            for (host, profileId) in added {
                table[bindingKey(forHost: host)] = profileId
            }
        }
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
    ///
    /// A host bound to WireGuard is never direct: its route carries every
    /// destination through that profile's proxy with no failover, and while the
    /// tunnel publishes none it is blocked (`isBlocked`): sessions built on it
    /// reach nothing.
    struct Snapshot: Sendable, Equatable {
        /// Whose proxy this route holds. Nil means direct; a WireGuard provider
        /// with no proxy is a blocked route.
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

        /// A provider is named but has no proxy to carry the route.
        var isBlocked: Bool { provider != nil && proxy == nil }

        /// The generation uploaded telemetry and client logs carry: the
        /// tailnet's only. A WireGuard route reports 0, as a direct one does,
        /// so uploads never tell which servers use WireGuard.
        var telemetryGeneration: UInt64 { provider == .tailnet ? generation : 0 }

        /// The route of a host bound to `profileId`: every destination through
        /// its tunnel's published proxy, no failover; blocked while none is published.
        static func wireGuard(profileId: String) -> Self {
            let provider = TunnelProviderID.wireGuard(profileId: profileId)
            let published = TunnelRoute.publication(for: provider)
            return Self(
                provider: provider,
                proxy: published?.proxy,
                generation: published?.generation ?? 0,
                matchDomains: [],
                allowFailover: false
            )
        }

        /// The route for `host`: its WireGuard binding's, else the tailnet's
        /// published proxy under the learned suffix.
        static func forHost(_ host: String?) -> Self {
            if let host, let profileId = TunnelRoute.wireGuardProfileId(forHost: host) {
                return wireGuard(profileId: profileId)
            }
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
    /// public hosts stay direct. On Mac Catalyst, also registers
    /// `UnixSocketURLProtocol` so same-Mac owner-socket URLs route over
    /// `NWConnection(.unix)`.
    static func apply(to configuration: URLSessionConfiguration, route: Snapshot) {
        if PlatformCapabilities.localUnixSocketPairing {
            UnixSocketURLProtocol.register(on: configuration)
        }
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

    /// One proxy entry for one host's route: its match domains and failover. A
    /// blocked route gets `blockedProxy`, so its sessions fail instead of going direct.
    static func socksConfiguration(_ route: Snapshot) -> ProxyConfiguration? {
        guard var socks = everyHostConfiguration(route.isBlocked ? blockedProxy : route.proxy) else { return nil }
        socks.matchDomains = route.matchDomains
        socks.allowFailover = route.allowFailover
        return socks
    }

    /// A SOCKS proxy nothing can answer: loopback port 0 is never connectable,
    /// so every connection through it fails before it leaves the device.
    static let blockedProxy = TunnelSOCKSProxy(host: "127.0.0.1", port: 0, username: "blocked", credential: "blocked")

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
