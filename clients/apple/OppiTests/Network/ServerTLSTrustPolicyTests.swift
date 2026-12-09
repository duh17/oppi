import Foundation
import Testing
@testable import Oppi

@Suite("Server TLS trust policy")
struct ServerTLSTrustPolicyTests {
    @Test func httpsIsRequired() {
        #expect(ServerTLSTrustPolicy.requiresHTTPS(scheme: "https"))
        #expect(ServerTLSTrustPolicy.requiresHTTPS(scheme: "HTTPS"))
        #expect(!ServerTLSTrustPolicy.requiresHTTPS(scheme: "http"))
        #expect(!ServerTLSTrustPolicy.requiresHTTPS(scheme: nil))
    }

    @Test func configuredPinIsAuthoritativeForTailscaleHosts() {
        #expect(
            ServerTLSTrustPolicy.decision(
                pinnedLeafFingerprint: "sha256:pin",
                presentedFingerprint: "sha256:other",
                host: "mac-studio.tail123.ts.net"
            ) == .reject
        )
        #expect(
            ServerTLSTrustPolicy.decision(
                pinnedLeafFingerprint: "sha256:pin",
                presentedFingerprint: "sha256:pin",
                host: "mac-studio.tail123.ts.net"
            ) == .pinMatch
        )
    }

    @Test func noPinTailscaleUsesPublicCA() {
        #expect(
            ServerTLSTrustPolicy.decision(
                pinnedLeafFingerprint: nil,
                presentedFingerprint: "sha256:rotating",
                host: "mac-studio.tail123.ts.net"
            ) == .publicCAFallback
        )
    }

    @Test func noPinPublicDomainUsesPublicCA() {
        #expect(
            ServerTLSTrustPolicy.decision(
                pinnedLeafFingerprint: nil,
                presentedFingerprint: "sha256:public-leaf",
                host: "oppi.example.com"
            ) == .publicCAFallback
        )
        #expect(ServerTLSTrustPolicy.allowsPublicCATrustFallback(forHost: "oppi.example.com"))
        #expect(!TailnetHostMatch(learnedSuffix: "oppi.test").contains("oppi.example.com"))
    }

    /// A learned tailnet suffix is routing only: trust treats its names like
    /// any other DNS name, and only Tailscale's own names refuse a pin.
    @Test func learnedTailnetNameIsAPlainDNSNameForTrust() {
        for host in ["mac.oppi.test", "MAC.OPPI.TEST.", "oppi.example.com", "192.168.1.9", "mac.local"] {
            #expect(ServerTLSTrustPolicy.allowsPinnedLeaf(forHost: host), "\(host)")
        }
        for host in ["mac-studio.tail123.ts.net", "NODE.beta.tailscale.net", "mac-studio.tail123.ts.net."] {
            #expect(!ServerTLSTrustPolicy.allowsPinnedLeaf(forHost: host), "\(host)")
        }
        #expect(ServerTLSTrustPolicy.allowsPublicCATrustFallback(forHost: "mac.oppi.test"))
        #expect(!ServerTLSTrustPolicy.allowsPublicCATrustFallback(forHost: "mac.oppi.test", pinnedLeafFingerprint: "sha256:pin"))
    }

    @Test func noPinIPAndLocalRejectPublicCA() {
        #expect(
            ServerTLSTrustPolicy.decision(
                pinnedLeafFingerprint: nil,
                presentedFingerprint: "sha256:leaf",
                host: "192.168.1.9"
            ) == .reject
        )
        #expect(
            ServerTLSTrustPolicy.decision(
                pinnedLeafFingerprint: nil,
                presentedFingerprint: "sha256:leaf",
                host: "mac.local"
            ) == .reject
        )
        #expect(!ServerTLSTrustPolicy.allowsPublicCATrustFallback(forHost: "192.168.1.9"))
        #expect(!ServerTLSTrustPolicy.allowsPublicCATrustFallback(forHost: "mac.local"))
    }
}
