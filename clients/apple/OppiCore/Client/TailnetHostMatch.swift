import Foundation

/// Answers "is this host in my tailnet?": a Tailscale name (`tailscaleSuffixes`)
/// or a name under the MagicDNS suffix learned from the in-app node's LocalAPI
/// status (a Headscale `dns.base_domain`, say).
///
/// The learned suffix lives in `UserDefaults.standard` so launch can answer
/// offline before the node has a netmap. Only the app's node writes it; the
/// Share extension has its own defaults domain and no node, so there `current`
/// is `tailscale` (the Tailscale names alone).
struct TailnetHostMatch: Equatable, Sendable {
    /// Tailscale's own MagicDNS suffixes. Tailscale issues their certificates
    /// (`ServerTLSTrustPolicy.allowsPinnedLeaf`), and the node's SOCKS route
    /// carries them with failover (`TailnetTransportRoute.Snapshot`).
    static let tailscaleSuffixes = ["ts.net", "beta.tailscale.net"]

    /// The Tailscale names alone, with nothing learned.
    static let tailscale = Self(learnedSuffix: nil)

    /// A MagicDNS suffix outside `tailscaleSuffixes`, normalized: lowercase,
    /// no trailing dot, at least two labels.
    let learnedSuffix: String?

    init(learnedSuffix: String?) {
        self.learnedSuffix = learnedSuffix.flatMap(Self.learnableSuffix)
    }

    /// An IP literal is never a tailnet name, whatever the learned suffix.
    func contains(_ host: String) -> Bool {
        let name = Self.normalized(host)
        if ServerTLSTrustPolicy.isIPLiteral(name) { return false }
        if Self.isTailscaleName(normalized: name) { return true }
        guard let learnedSuffix else { return false }
        return name.hasSuffix("." + learnedSuffix)
    }

    /// A name under `tailscaleSuffixes`, with or without a trailing dot.
    static func isTailscaleName(_ host: String) -> Bool {
        isTailscaleName(normalized: normalized(host))
    }

    private static func isTailscaleName(normalized name: String) -> Bool {
        tailscaleSuffixes.contains { name.hasSuffix("." + $0) }
    }

    private static func normalized(_ host: String) -> String {
        var name = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while name.hasSuffix(".") { name.removeLast() }
        return name
    }

    /// A suffix worth matching: two or more hostname labels, and not a
    /// Tailscale name already covered by `tailscaleSuffixes`. With MagicDNS
    /// off, Headscale names nodes `host.`, so the derived suffix is one label
    /// (the node's own name) and is refused here. No top-level domain is all
    /// digits, so a suffix ending in one (`1.10`) is refused: it would claim
    /// IP addresses for the tailnet.
    private static func learnableSuffix(_ value: String) -> String? {
        let suffix = normalized(value)
        let labels = suffix.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2,
              labels.last?.allSatisfy(\.isNumber) == false,
              labels.allSatisfy({ label in
                  !label.isEmpty && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
              }) else { return nil }
        let isTailscale = tailscaleSuffixes.contains { suffix == $0 || suffix.hasSuffix("." + $0) }
        return isTailscale ? nil : suffix
    }

    // MARK: - Learned suffix

    private static let learnedSuffixKey = "tailnet.magicDNSSuffix"

    #if DEBUG
    /// Replaces `current` inside one test's task, so suites running in
    /// parallel never see each other's suffix. Nil in production.
    @TaskLocal static var _currentForTesting: Self?
    #endif

    /// The persisted match; `tailscale` until a status read teaches a suffix.
    static var current: Self {
        #if DEBUG
        if let match = _currentForTesting { return match }
        #endif
        return stored(in: .standard)
    }

    static func stored(in defaults: UserDefaults) -> Self {
        Self(learnedSuffix: defaults.string(forKey: learnedSuffixKey))
    }

    /// Folds one LocalAPI status read (`CurrentTailnet.MagicDNSEnabled`,
    /// `CurrentTailnet.MagicDNSSuffix`) into the persisted suffix. A status
    /// without them (no netmap yet) keeps the last good suffix; MagicDNS off,
    /// or a suffix that is too short or Tailscale's own, clears it. Returns
    /// whether the persisted suffix changed.
    @discardableResult
    static func learn(magicDNSEnabled: Bool?, magicDNSSuffix: String?, in defaults: UserDefaults = .standard) -> Bool {
        let previous = stored(in: defaults).learnedSuffix
        let next: String?
        switch magicDNSEnabled {
        case nil:
            next = previous
        case false?:
            next = nil
        case true?:
            if let magicDNSSuffix, !normalized(magicDNSSuffix).isEmpty {
                next = learnableSuffix(magicDNSSuffix)
            } else {
                next = previous
            }
        }
        guard next != previous else { return false }
        if let next {
            defaults.set(next, forKey: learnedSuffixKey)
        } else {
            defaults.removeObject(forKey: learnedSuffixKey)
        }
        return true
    }

    /// Drops the learned suffix: it belongs to the control server that taught it.
    static func forget(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: learnedSuffixKey)
    }
}
