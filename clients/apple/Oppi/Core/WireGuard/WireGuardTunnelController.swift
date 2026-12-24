import Darwin
import Foundation
import OSLog

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "WireGuard")

/// A running WireGuard tunnel: the bridge's handle and its loopback SOCKS5 proxy.
struct WireGuardTunnel: Equatable, Sendable {
    let handle: Int32
    let proxy: TunnelSOCKSProxy
}

/// Why a server bound to a WireGuard profile has no route. Such a server never
/// connects directly instead.
enum WireGuardRouteError: LocalizedError, Equatable {
    /// The bound profile is not on this device (deleted, or never restored).
    case profileMissing
    /// The profiles could not be read from the Keychain (the device is locked).
    case profilesUnavailable
    /// The bridge refused the configuration or could not open its proxy.
    case startFailed(String)
    case timedOut
    /// The tunnel stopped before it was ready (the app left the foreground, or
    /// no server uses the profile any more).
    case stopped
    /// Nothing here runs WireGuard tunnels: the route's default until the
    /// coordinator hands it this controller.
    case unsupported

    var errorDescription: String? {
        switch self {
        case .profileMissing:
            String(localized: "This server\u{2019}s WireGuard configuration is missing. Choose one in the server\u{2019}s settings.")
        case .profilesUnavailable:
            String(localized: "WireGuard configurations can\u{2019}t be read until this device is unlocked.")
        case .startFailed(let message):
            String(localized: "WireGuard couldn\u{2019}t start: \(message)")
        case .timedOut:
            String(localized: "WireGuard didn\u{2019}t start in time.")
        case .stopped:
            String(localized: "WireGuard stopped before the server answered.")
        case .unsupported:
            String(localized: "WireGuard isn\u{2019}t available on this device.")
        }
    }

    /// A log value: never the bridge's message, which can name the endpoint.
    var kind: String {
        switch self {
        case .profileMissing: "profile_missing"
        case .profilesUnavailable: "profiles_unavailable"
        case .startFailed: "start_failed"
        case .timedOut: "timed_out"
        case .stopped: "stopped"
        case .unsupported: "unsupported"
        }
    }
}

/// Runs one WireGuard tunnel per profile that a bound server needs, and
/// publishes its proxy to `TunnelRoute` under `.wireGuard(profileId:)`.
///
/// A tunnel starts on demand, when a bound server's route is prepared
/// (`prepare`), and stops when no server uses its profile (`retain`) or when the
/// app closes its connections before iOS suspends it (`stopAll`); the next
/// preparation after the app returns starts it again. Starts and stops of one
/// profile run one after another (`lifecycle`): a tunnel never starts while the
/// same profile's previous tunnel, with the same key, is still stopping.
@MainActor
final class WireGuardTunnelController {
    /// The bridge seam: start a tunnel for a configuration, stop one, and ask
    /// whether a running one's loopback proxy still accepts connections.
    struct Bridge: Sendable {
        var start: @Sendable (WireGuardConfiguration) async throws -> WireGuardTunnel
        var stop: @Sendable (WireGuardTunnel) async -> Void
        var isListening: @Sendable (WireGuardTunnel) async -> Bool
    }

    /// Called with a profile id when its tunnel's proxy appears or goes away
    /// while the app is in use. Not called by `stopAll`: the app is leaving,
    /// and a rebuild would only start the tunnel again.
    var onRouteChange: (@MainActor (String) -> Void)?

    private enum State {
        case starting
        case running(WireGuardTunnel)
    }

    private let profiles: WireGuardProfileStore
    private let bridge: Bridge
    private let startDeadline: Duration
    private var generation: UInt64 = 0
    private var tunnels: [String: (generation: UInt64, state: State)] = [:]
    /// Per profile, the last start or stop; the next one waits for it.
    private var lifecycle: [String: Task<Void, Never>] = [:]
    private var waiters: [String: [UUID: CheckedContinuation<Void, Error>]] = [:]

    init(profiles: WireGuardProfileStore, bridge: Bridge = .live, startDeadline: Duration = .seconds(6)) {
        self.profiles = profiles
        self.bridge = bridge
        self.startDeadline = startDeadline
    }

    /// Profiles whose tunnel runs or is starting.
    var activeProfileIds: Set<String> { Set(tunnels.keys) }

    /// Returns once `profileId`'s tunnel runs and its proxy is published,
    /// starting it when needed. Throws `WireGuardRouteError` when the profile
    /// cannot be read or the tunnel does not start within the deadline.
    ///
    /// A tunnel left running across a suspension that skipped `stopAll` (a
    /// background wake) may have lost its loopback listener to iOS: one whose
    /// proxy no longer accepts connections is restarted, once per call.
    func prepare(profileId: String) async throws {
        if case .running(let tunnel)? = tunnels[profileId]?.state {
            let listening = await bridge.isListening(tunnel)
            switch tunnels[profileId]?.state {
            case .running(let current)? where current == tunnel && !listening:
                ClientLog.warning("WireGuard", "Tunnel proxy stopped listening; restarting", metadata: ["provider": "wireguard"])
                stop(profileId, notify: false)
                try start(profileId)
            case .running?:
                return
            case .starting?:
                break
            case nil:
                throw WireGuardRouteError.stopped
            }
        } else if tunnels[profileId] == nil {
            try start(profileId)
        }
        try await waitForStart(profileId)
    }

    /// Stops every tunnel whose profile is not in `profileIds`.
    func retain(profileIds: Set<String>) {
        for profileId in tunnels.keys where !profileIds.contains(profileId) {
            stop(profileId, notify: false)
        }
    }

    /// Stops every tunnel: the app is closing its connections before iOS
    /// suspends it, and a suspended app's tunnel cannot run.
    func stopAll() {
        for profileId in tunnels.keys { stop(profileId, notify: false) }
    }

    /// Waits until every start and stop begun so far has finished.
    func settle() async {
        for task in lifecycle.values { await task.value }
    }

    private func start(_ profileId: String) throws {
        if profiles.loadState != .loaded { profiles.load() }
        guard profiles.loadState == .loaded else { throw WireGuardRouteError.profilesUnavailable }
        guard let configuration = profiles.profile(id: profileId)?.configuration else {
            throw WireGuardRouteError.profileMissing
        }
        generation &+= 1
        let generation = generation
        tunnels[profileId] = (generation, .starting)
        let previous = lifecycle[profileId]
        let bridge = bridge
        // A `bridge.start` that never returns would hold this profile's chain:
        // every later preparation would time out until relaunch.
        lifecycle[profileId] = Task { [weak self] in
            await previous?.value
            // Stopped before it began: nothing to start.
            guard self?.tunnels[profileId]?.generation == generation else { return }
            let result: Result<WireGuardTunnel, Error>
            do { result = .success(try await bridge.start(configuration)) } catch { result = .failure(error) }
            if let self {
                await self.finishStart(profileId, generation: generation, result: result)
            } else if case .success(let tunnel) = result {
                await bridge.stop(tunnel)
            }
        }
    }

    private func finishStart(_ profileId: String, generation: UInt64, result: Result<WireGuardTunnel, Error>) async {
        guard tunnels[profileId]?.generation == generation else {
            // A stop came first; this tunnel was never published.
            if case .success(let tunnel) = result { await bridge.stop(tunnel) }
            return
        }
        switch result {
        case .success(let tunnel):
            tunnels[profileId] = (generation, .running(tunnel))
            TunnelRoute.publish(tunnel.proxy, generation: generation, for: .wireGuard(profileId: profileId))
            // The generation stays in this device's log; uploads carry 0 (`telemetryGeneration`).
            logger.info("Published tunnel route at generation \(generation, privacy: .public)")
            ClientLog.info("WireGuard", "Published tunnel route", metadata: ["provider": "wireguard"])
            resumeWaiters(profileId, with: .success(()))
            onRouteChange?(profileId)
        case .failure(let error):
            tunnels[profileId] = nil
            let failure = error as? WireGuardRouteError ?? .startFailed(error.localizedDescription)
            ClientLog.error("WireGuard", "Tunnel failed to start", metadata: [
                "provider": "wireguard",
                "reason": failure.kind,
            ])
            resumeWaiters(profileId, with: .failure(failure))
        }
    }

    private func stop(_ profileId: String, notify: Bool) {
        guard let entry = tunnels.removeValue(forKey: profileId) else { return }
        resumeWaiters(profileId, with: .failure(WireGuardRouteError.stopped))
        let previous = lifecycle[profileId]
        let bridge = bridge
        lifecycle[profileId] = Task {
            // A start still running sees the stop when it ends and stops its own tunnel.
            await previous?.value
            if case .running(let tunnel) = entry.state { await bridge.stop(tunnel) }
        }
        guard case .running = entry.state else { return }
        TunnelRoute.publish(nil, for: .wireGuard(profileId: profileId))
        ClientLog.info("WireGuard", "Withdrew tunnel route", metadata: ["provider": "wireguard"])
        if notify { onRouteChange?(profileId) }
    }

    /// Waits for the start in flight to publish, fail, or be stopped, at most `startDeadline`.
    private func waitForStart(_ profileId: String) async throws {
        let id = UUID()
        let deadline = startDeadline
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                waiters[profileId, default: [:]][id] = continuation
                Task { [weak self] in
                    try? await Task.sleep(for: deadline)
                    self?.resumeWaiter(profileId, id, with: .failure(WireGuardRouteError.timedOut))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumeWaiter(profileId, id, with: .failure(CancellationError()))
            }
        }
    }

    private func resumeWaiter(_ profileId: String, _ id: UUID, with result: Result<Void, Error>) {
        waiters[profileId]?.removeValue(forKey: id)?.resume(with: result)
    }

    private func resumeWaiters(_ profileId: String, with result: Result<Void, Error>) {
        guard let pending = waiters.removeValue(forKey: profileId) else { return }
        for continuation in pending.values { continuation.resume(with: result) }
    }
}

// MARK: - Pairing

extension WireGuardTunnelController {
    /// Which profile a new pairing with `host` goes through.
    enum PairingMatch: Equatable, Sendable {
        /// Not an IP literal, or inside no profile's AllowedIPs.
        case none
        /// One profile matched on a specific (non-`/0`) prefix: auto-bind.
        case profile(String)
        /// No specific prefix matched, and exactly one profile matched on a
        /// `/0` default route of the address's family: ask before binding.
        case fullTunnel(profileId: String, name: String)
        /// Inside more than one profile's AllowedIPs at the same, longest
        /// prefix: Oppi cannot tell which one the person means.
        case ambiguous
    }

    /// The profile whose peers' AllowedIPs hold `host` with the longest prefix.
    /// A host name never matches: tunnels carry IP addresses only. A `/0`
    /// default route never auto-binds: when it is the only match, callers get
    /// `.fullTunnel` so they can ask the person before binding.
    nonisolated static func pairingMatch(forHost host: String, among profiles: [WireGuardProfile]) -> PairingMatch {
        let literal = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        guard !literal.contains("/"), let address = Self.addressBytes(literal) else { return .none }
        var best = -1
        var bestProfiles: [(id: String, name: String)] = []
        for profile in profiles {
            let length = profile.configuration.peers
                .flatMap(\.allowedIPs)
                .filter { prefix in
                    Self.addressBytes(prefix.address).map { Self.prefix($0, length: prefix.length, holds: address) } ?? false
                }
                .map(\.length)
                .max() ?? -1
            guard length >= 0 else { continue }
            if length > best {
                best = length
                bestProfiles = [(profile.id, profile.name)]
            } else if length == best {
                bestProfiles.append((profile.id, profile.name))
            }
        }
        switch bestProfiles.count {
        case 0:
            return .none
        case 1:
            let winner = bestProfiles[0]
            return best == 0 ? .fullTunnel(profileId: winner.id, name: winner.name) : .profile(winner.id)
        default:
            return .ambiguous
        }
    }

    /// An IPv4 (4 bytes) or IPv6 (16 bytes) literal's bytes.
    nonisolated private static func addressBytes(_ text: String) -> [UInt8]? {
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            return withUnsafeBytes(of: &v4) { Array($0) }
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, text, &v6) == 1 {
            return withUnsafeBytes(of: &v6) { Array($0) }
        }
        return nil
    }

    /// Whether the first `length` bits of `network` and `address` agree (same family only).
    nonisolated private static func prefix(_ network: [UInt8], length: Int, holds address: [UInt8]) -> Bool {
        guard network.count == address.count, length <= network.count * 8 else { return false }
        var remaining = length
        for index in network.indices where remaining > 0 {
            let bits = min(8, remaining)
            let mask = UInt8(truncatingIfNeeded: 0xFF << (8 - bits))
            guard network[index] & mask == address[index] & mask else { return false }
            remaining -= bits
        }
        return true
    }
}
