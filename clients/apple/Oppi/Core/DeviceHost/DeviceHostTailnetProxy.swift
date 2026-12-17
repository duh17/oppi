import Foundation
import PiDeviceKit

/// Resolves Oppi's in-app tunnel SOCKS5 proxy (WireGuard or embedded Tailscale) for
/// on-device Pi fetch and custom-endpoint probe requests.
///
/// Honors `TunnelRoute.Snapshot.forHost(host)` first — including WireGuard bindings and
/// their fail-closed blocked state when a bound WireGuard tunnel is down. Only when that
/// snapshot is `.direct` does a Tailscale IP literal (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`)
/// route through the embedded tailnet SOCKS5 proxy if running.
enum DeviceHostTailnetProxy {
    static func route(forHost host: String) -> PiRuntimeProxyRoute? {
        let snapshot = TunnelRoute.Snapshot.forHost(host)
        if let socks = TunnelRoute.socksConfiguration(snapshot) {
            let providerKey: String
            switch snapshot.provider {
            case .tailnet:
                providerKey = "tailnet-dns"
            case .wireGuard(let profileId):
                providerKey = snapshot.isBlocked ? "wg-blocked-\(profileId)" : "wg-\(profileId)"
            case nil:
                providerKey = "proxy"
            }
            let scope = snapshot.matchDomains.joined(separator: ",")
            return PiRuntimeProxyRoute(
                cacheKey: "\(providerKey)-\(snapshot.generation)-\(scope)-\(snapshot.allowFailover)-\(snapshot.isBlocked)",
                proxyConfigurations: [socks],
                routesOverTailscale: snapshot.provider == .tailnet
            )
        }

        if snapshot == .direct,
           PiEndpointURLPolicy.classifyHost(host) == .tailscaleIP,
           let published = TunnelRoute.publication(for: .tailnet),
           let socks = TunnelRoute.everyHostConfiguration(published.proxy) {
            return PiRuntimeProxyRoute(
                cacheKey: "tailnet-ip-\(published.generation)",
                proxyConfigurations: [socks],
                routesOverTailscale: true
            )
        }

        return nil
    }
}
