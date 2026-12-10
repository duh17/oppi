#if DEBUG
import CryptoKit
import Foundation
import UIKit

/// The settings sweep's WireGuard pages (`wireguard*`, `server-settings-wireguard*`):
/// two configurations in memory, Home used by the sweep's server. Every key is
/// made fresh at launch, so no capture shows a key anyone uses.
@MainActor
enum WireGuardPreviewFixture {
    /// The pages that read this fixture.
    static func covers(_ page: String) -> Bool {
        page.hasPrefix("wireguard") || page.hasPrefix("server-settings-wireguard")
    }

    static let homeId = "wg-preview-home"
    static let officeId = "wg-preview-office"

    /// The configuration the sweep's server uses: none on the `-empty` pages,
    /// one this device no longer has on `server-settings-wireguard-missing`.
    static func boundProfileId(page: String) -> String? {
        if page.hasSuffix("-empty") { return nil }
        if page == "server-settings-wireguard-missing" { return "wg-preview-gone" }
        return homeId
    }

    /// The configurations the page lists: none on the `-empty` pages.
    static func profiles(page: String) -> [WireGuardProfile] {
        guard !page.hasSuffix("-empty") else { return [] }
        return [
            WireGuardProfile(id: homeId, name: "Home", configuration: WireGuardConfiguration(
                privateKey: freshKey(),
                addresses: prefixes("10.8.0.2/32", "fd86:ea04:1115::2/128"),
                dns: ["10.8.0.1"],
                mtu: nil,
                peers: [WireGuardConfiguration.Peer(
                    publicKey: freshKey(),
                    presharedKey: nil,
                    endpoint: endpoint("vpn.example.net:51820"),
                    allowedIPs: prefixes("10.8.0.0/24", "fd86:ea04:1115::/64"),
                    persistentKeepalive: 25
                )]
            )),
            WireGuardProfile(id: officeId, name: "Office", configuration: WireGuardConfiguration(
                privateKey: freshKey(),
                addresses: prefixes("10.20.0.5/32"),
                dns: [],
                mtu: 1420,
                peers: [WireGuardConfiguration.Peer(
                    publicKey: freshKey(),
                    presharedKey: freshKey(),
                    endpoint: endpoint("[2001:db8::1]:51820"),
                    allowedIPs: prefixes("10.20.0.0/16"),
                    persistentKeepalive: nil
                )]
            )),
        ]
    }

    /// The configuration Add Configuration starts with: a usable one with a
    /// wg-quick key Oppi skips on `wireguard-add`, one whose Endpoint has no
    /// port on `wireguard-add-error`.
    static func pastedText(page: String) -> String {
        let endpoint = page == "wireguard-add-error" ? "vpn.example.net" : "vpn.example.net:51820"
        return """
            [Interface]
            PrivateKey = \(freshKey().base64)
            Address = 10.8.0.3/32, fd86:ea04:1115::3/128
            DNS = 10.8.0.1
            PostUp = iptables -A FORWARD -i %i -j ACCEPT

            [Peer]
            PublicKey = \(freshKey().base64)
            Endpoint = \(endpoint)
            AllowedIPs = 10.8.0.0/24, fd86:ea04:1115::/64
            PersistentKeepalive = 25
            """
    }

    private static func freshKey() -> WireGuardKey {
        guard let key = WireGuardKey(rawValue: Curve25519.KeyAgreement.PrivateKey().rawRepresentation) else {
            preconditionFailure("An X25519 key is 32 bytes")
        }
        return key
    }

    private static func endpoint(_ text: String) -> WireGuardEndpoint {
        guard let endpoint = WireGuardEndpoint(text) else { preconditionFailure("Not an endpoint: \(text)") }
        return endpoint
    }

    private static func prefixes(_ texts: String...) -> [WireGuardIPPrefix] {
        texts.compactMap(WireGuardIPPrefix.init)
    }
}

/// Hosts OnboardingViewController and immediately presents the full-tunnel
/// "Pair Through WireGuard?" alert once mounted, for design review captures.
@MainActor
final class WireGuardFullTunnelPromptPreviewController: UIViewController {
    private let root: AppRootEnvironment
    private var didPresentPrompt = false

    init(root: AppRootEnvironment) {
        self.root = root
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        let onboarding = OnboardingViewController(root: root, mode: .addServer, canScan: true)
        addChild(onboarding)
        onboarding.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(onboarding.view)
        NSLayoutConstraint.activate([
            onboarding.view.topAnchor.constraint(equalTo: view.topAnchor),
            onboarding.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            onboarding.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            onboarding.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        onboarding.didMove(toParent: self)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didPresentPrompt else { return }
        didPresentPrompt = true
        WireGuardPairingPrompt.confirmation(profileName: "Home VPN", host: "10.67.0.1")
            .present(from: self, anchor: nil, onConfirm: {}, onCancel: {})
    }
}
#endif
