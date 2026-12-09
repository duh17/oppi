import Foundation
import OSLog
// TailscaleKit has no Mac Catalyst build; the Mac build gets the type at the
// end of this file instead.
#if !targetEnvironment(macCatalyst)
import TailscaleKit

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "Tailnet")

/// Owns Oppi's embedded userspace Tailscale node (official TailscaleKit).
///
/// The node joins the tailnet as its own device through interactive login; no
/// Network Extension, VPN profile, or auth key is involved. Login and run state
/// come from the IPN bus, the machine list from LocalAPI status, and while the
/// node runs its loopback SOCKS5 proxy is published to `TunnelRoute`
/// for Oppi HTTPS/WSS to tailnet names. Each status read refreshes the learned
/// MagicDNS suffix (`TailnetHostMatch`), which the route also carries.
///
/// After Connect, launch starts the node only when a paired tailnet host
/// needs it. Otherwise Settings, SSH preflight, or a tailnet connection
/// start it lazily. Disconnect stays off across launches.
@MainActor @Observable
final class TailnetNodeController {
    static let shared = TailnetNodeController()

    private(set) var isStarted = false
    private(set) var status = TailnetNodeStatus()
    private(set) var snapshot: TailnetStatusSnapshot?
    private(set) var failure: String?

    var state: TailnetNodeState {
        guard isStarted else { return .off }
        if let failure { return .failed(failure) }
        return status.nodeState
    }

    var onlinePeers: [TailnetPeer] { snapshot?.onlinePeers ?? [] }

    /// Called when the SOCKS route appears, moves, or goes away. Transports bake
    /// the route into their URLSession, so paired tailnet servers must rebuild.
    @ObservationIgnored var onRouteChange: (@MainActor () -> Void)?

    @ObservationIgnored private var node: TailscaleNode?
    /// The node lifecycle as one chain: each start's node creation and each
    /// stop's close runs after the one before it. A start's
    /// `prepareStateDirectory` may delete the state folder, so it must never
    /// overlap an older node still starting or closing in that folder.
    @ObservationIgnored private var lifecycle: Task<Void, Never>?
    @ObservationIgnored private var busProcessor: MessageProcessor?
    @ObservationIgnored private var generation: UInt64 = 0
    /// False until the current bus watch delivers a notification. A watch that
    /// fails before delivering means the loopback listener is gone (iOS
    /// reclaims it from a suspended app), so the node must be recreated.
    @ObservationIgnored private var busDeliveredSinceWatch = false
    @ObservationIgnored private var lastNodeRestart: ContinuousClock.Instant?
    @ObservationIgnored private var peerRefresh: Task<Void, Never>?
    /// `TunnelRoute` is process-wide; only the controller that
    /// published a route withdraws it.
    @ObservationIgnored private var ownsRoute = false

    private let waitForProtectedData: @MainActor () async -> Void
    private let startNode: @MainActor () async throws -> TailscaleNode

    init(
        waitForProtectedData: @escaping @MainActor () async -> Void = { await ProtectedDataAvailability.wait() },
        startNode: @escaping @MainActor () async throws -> TailscaleNode = {
            try await TailnetNodeController.makeNode(logSink: TailnetLogSink())
        }
    ) {
        self.waitForProtectedData = waitForProtectedData
        self.startNode = startNode
    }

    private static let nodeRestartInterval: Duration = .seconds(30)
    /// Peer deltas arrive per peer (Online/LastSeen flips included); one status
    /// read covers a burst. Matches the ~3 s cadence of the retired netmap
    /// rate limit.
    private static let peerRefreshDelay: Duration = .seconds(3)

    /// tailscale.com v1.104 rejects the netmap (1 << 3) and rate-limit (1 << 8)
    /// bits TailscaleKit still names, failing the watch. Peer changes
    /// (1 << 12) and their narrow patches (1 << 15) replace netmap pushes.
    /// TailscaleKit's `Ipn.Notify` has no fields for them, so any notification
    /// without a backend state counts as a possible peer change.
    private static let busMask: Ipn.NotifyWatchOpt = [
        .initialState,
        Ipn.NotifyWatchOpt(rawValue: 1 << 12),
        Ipn.NotifyWatchOpt(rawValue: 1 << 15),
    ]

    // MARK: - Lifecycle

    /// Launch starts the node only when Tailnet is enabled and a paired server
    /// host is in the tailnet (`TailnetHostMatch`, whose learned suffix is
    /// persisted so this answers before the node has a netmap).
    nonisolated static func shouldStartAtLaunch(
        isEnabled: Bool,
        pairedHosts: some Sequence<String>,
        hostMatch: TailnetHostMatch
    ) -> Bool {
        guard isEnabled else { return false }
        return pairedHosts.contains(where: hostMatch.contains)
    }

    func startIfEnabled() {
        guard AppPreferences.Tailnet.isEnabled else { return }
        start()
    }

    func startAtLaunchIfNeeded(pairedHosts: some Sequence<String>) {
        guard Self.shouldStartAtLaunch(
            isEnabled: AppPreferences.Tailnet.isEnabled,
            pairedHosts: pairedHosts,
            hostMatch: .current
        ) else { return }
        start()
    }

    func connect() {
        AppPreferences.Tailnet.setEnabled(true)
        start()
    }

    #if DEBUG
    /// Shows a settled node in screenshot previews without starting TailscaleKit.
    func applyPreviewSnapshot(_ snapshot: TailnetStatusSnapshot) {
        isStarted = true
        failure = nil
        var next = TailnetNodeStatus()
        next.apply(snapshot)
        status = next
        self.snapshot = snapshot
    }
    #endif

    func disconnect() async {
        AppPreferences.Tailnet.setEnabled(false)
        await stop()
    }

    /// Recreates the node from its saved state after a failure.
    func restart() async {
        await stop()
        start()
    }

    /// Switches the control server (`nil` is Tailscale). The node's saved
    /// state belongs to the server it registered with, so the next start
    /// deletes it (`prepareStateDirectory`) and the user signs in again on the
    /// new server; the MagicDNS suffix the old one taught is forgotten too. A
    /// running node stops and, when the tailnet is enabled, starts again at
    /// once. An unchanged address does nothing.
    func setControlURL(_ url: URL?) async {
        guard AppPreferences.Tailnet.controlURL != .success(url) else { return }
        AppPreferences.Tailnet.setControlURL(url)
        TailnetHostMatch.forget()
        ClientLog.info("Tailnet", "Control server changed", metadata: ["custom": String(url != nil)])
        guard isStarted else { return }
        await stop()
        startIfEnabled()
    }

    /// `.running` can land before `publishRoute` finishes. Bootstrap URLSessions
    /// snapshot SOCKS at creation, so pairing waits for this generation's proxy.
    func waitUntilCurrentGenerationProxyReady(timeout: Duration = .seconds(20)) async throws {
        let expectedGeneration = generation
        try await TailnetSameUserPairing.waitForCurrentGenerationProxy(
            expectedGeneration: expectedGeneration,
            timeout: timeout,
            generation: { [weak self] in self?.generation ?? 0 },
            nodeState: { [weak self] in self?.state ?? .off },
            proxy: { TunnelRoute.proxy(for: .tailnet) }
        )
    }

    private func start() {
        guard !isStarted else { return }
        isStarted = true
        failure = nil
        status = TailnetNodeStatus()
        snapshot = nil
        generation &+= 1
        let generation = generation
        ClientLog.info("Tailnet", "Starting embedded node")

        let previous = lifecycle
        lifecycle = Task { [weak self] in
            // tsnet opens its saved state (tailscaled.state, tailscaled.log.conf),
            // which the app's default protection class locks with the device.
            // iOS resumes Oppi in the background, often while locked, and a
            // node started then fails with "operation not permitted" and stays
            // failed. Start once the files are readable; until then the node
            // reads as starting.
            await self?.waitForProtectedData()
            // The older node must be closed, or done starting and closed,
            // before this one prepares the shared state folder.
            await previous?.value
            guard let self, self.generation == generation else { return }
            let node: TailscaleNode
            do {
                node = try await self.startNode()
            } catch {
                self.fail(generation, "Tailscale could not start: \(error.localizedDescription)")
                return
            }
            guard self.generation == generation else {
                try? await node.close()
                return
            }
            self.node = node
            await self.watchBus(node: node, generation: generation)
            // up() blocks until the node is Running, which may wait on login.
            // Bus notifications drive state; this only surfaces a hard failure.
            Task { [weak self] in
                do {
                    try await node.up()
                } catch {
                    self?.fail(generation, "Tailscale could not connect: \(error.localizedDescription)")
                }
            }
        }
    }

    /// A node still being created closes itself once it sees the new
    /// generation; the next start waits for that and for this close
    /// (`lifecycle`). Only a created node's close is awaited here.
    private func stop() async {
        generation &+= 1
        busProcessor?.cancel()
        busProcessor = nil
        peerRefresh?.cancel()
        peerRefresh = nil
        let node = self.node
        self.node = nil
        let previous = lifecycle
        let closing = Task {
            await previous?.value
            if let node {
                try? await node.close()
            }
        }
        // Chained before the route is withdrawn: the rebuild that withdrawal
        // triggers may start the node again.
        lifecycle = closing
        isStarted = false
        status = TailnetNodeStatus()
        snapshot = nil
        failure = nil
        unpublishRoute()
        if node != nil {
            await closing.value
        }
        ClientLog.info("Tailnet", "Stopped embedded node")
    }

    nonisolated private static func makeNode(logSink: TailnetLogSink) async throws -> TailscaleNode {
        let controlURL = try AppPreferences.Tailnet.controlURL.get()
        // tailscale_start and the state check do disk I/O; keep them off the main actor.
        return try await Task.detached {
            let directory = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            ).appending(path: "Tailscale", directoryHint: .isDirectory)
            let config = configuration(path: directory.path(percentEncoded: false), controlURL: controlURL)
            try prepareStateDirectory(directory, controlURL: config.controlURL)
            return try TailscaleNode(config: config, logger: logSink)
        }.value
    }

    /// The node's configuration; `nil` registers with Tailscale.
    nonisolated static func configuration(path: String, controlURL: URL?) -> Configuration {
        Configuration(
            hostName: hostName,
            path: path,
            authKey: nil,
            controlURL: controlURL?.absoluteString ?? kDefaultControlURL,
            ephemeral: false
        )
    }

    /// Names the control server the state directory's node registered with.
    nonisolated static let controlURLMarkerName = "oppi-control-url"

    /// Readies the node's state directory (node keys and login state) for
    /// `controlURL`. tsnet applies its control URL on every start but keeps
    /// the old login profile, so state from another control server is
    /// deleted, with the MagicDNS suffix it taught (`TailnetHostMatch`), and
    /// the node registers fresh. State with no marker predates
    /// custom control servers and belongs to Tailscale. Excluded from backup
    /// so a restore onto another device does not clone this tailnet identity.
    nonisolated static func prepareStateDirectory(_ directory: URL, controlURL: String) throws {
        let fileManager = FileManager.default
        let marker = directory.appending(path: controlURLMarkerName, directoryHint: .notDirectory)
        let recorded: String?
        do {
            recorded = try String(contentsOf: marker, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            recorded = nil
        }
        let owner = recorded ?? kDefaultControlURL
        if owner != controlURL {
            if fileManager.fileExists(atPath: directory.path(percentEncoded: false)) {
                try fileManager.removeItem(at: directory)
                TailnetHostMatch.forget()
                ClientLog.info("Tailnet", "Deleted node state from another control server")
            }
        }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var directory = directory
        try directory.setResourceValues(values)
        if recorded != controlURL {
            try Data(controlURL.utf8).write(to: marker, options: .atomic)
        }
    }

    private func fail(_ generation: UInt64, _ message: String) {
        guard generation == self.generation, isStarted else { return }
        logger.error("\(message, privacy: .public)")
        ClientLog.error("Tailnet", "Embedded node failed", metadata: ["error": message])
        failure = message
        unpublishRoute()
    }

    // MARK: - IPN bus

    private func watchBus(node: TailscaleNode, generation: UInt64) async {
        busProcessor?.cancel()
        busProcessor = nil
        busDeliveredSinceWatch = false
        let consumer = TailnetBusConsumer(
            onEvent: { [weak self] event in
                Task { @MainActor in self?.apply(event, generation: generation) }
            },
            onError: { [weak self] message in
                Task { @MainActor in await self?.handleBusError(message, generation: generation) }
            }
        )
        do {
            let client = LocalAPIClient(localNode: node, logger: TailnetLogSink())
            let processor = try await client.watchIPNBus(mask: Self.busMask, consumer: consumer)
            guard generation == self.generation else {
                processor.cancel()
                return
            }
            busProcessor = processor
        } catch {
            fail(generation, "Tailscale LocalAPI is unavailable: \(error.localizedDescription)")
        }
    }

    private func apply(_ event: TailnetBusEvent, generation: UInt64) {
        guard generation == self.generation else { return }
        busDeliveredSinceWatch = true
        let wasRunning = status.isRunning
        status.apply(event)
        if status.isRunning != wasRunning {
            ClientLog.info("Tailnet", "Backend state changed", metadata: [
                "state": status.backendState.rawValue,
            ])
            if status.isRunning {
                failure = nil
                Task { await publishRoute(generation: generation) }
            } else {
                unpublishRoute()
            }
        }
        if event.state != nil {
            Task { await refresh() }
        } else {
            schedulePeerRefresh()
        }
    }

    private func schedulePeerRefresh() {
        guard peerRefresh == nil else { return }
        peerRefresh = Task { [weak self] in
            try? await Task.sleep(for: Self.peerRefreshDelay)
            guard let self, !Task.isCancelled else { return }
            self.peerRefresh = nil
            await self.refresh()
        }
    }

    private func handleBusError(_ message: String, generation: UInt64) async {
        guard generation == self.generation, isStarted, let node else { return }
        logger.notice("IPN bus ended: \(message, privacy: .public)")
        if busDeliveredSinceWatch {
            // Idle long-poll timeout or a dropped stream; watch again.
            await watchBus(node: node, generation: generation)
            return
        }
        let now = ContinuousClock.now
        if let lastNodeRestart, now - lastNodeRestart < Self.nodeRestartInterval {
            fail(generation, "Tailscale LocalAPI is unavailable: \(message)")
            return
        }
        lastNodeRestart = now
        ClientLog.warning("Tailnet", "Recreating node after LocalAPI loss", metadata: ["error": message])
        await stop()
        start()
    }

    // MARK: - LocalAPI status

    /// Re-reads LocalAPI status for login state and the machine list. Uses the
    /// in-memory LocalAPI, which survives iOS reclaiming the loopback listener.
    func refresh() async {
        guard let node else { return }
        let generation = generation
        do {
            let data = try await node.statusJSON()
            let snapshot = try TailnetStatusProjection.snapshot(fromStatusJSON: data)
            guard generation == self.generation else { return }
            self.snapshot = snapshot
            // Learn before publishing: the route's match domains come from the
            // learned suffix (`TunnelRoute.Snapshot.forHost`).
            let suffixChanged = TailnetHostMatch.learn(
                magicDNSEnabled: snapshot.magicDNSEnabled,
                magicDNSSuffix: snapshot.magicDNSSuffix
            )
            let wasRunning = status.isRunning
            status.apply(snapshot)
            switch Self.routeUpdate(wasRunning: wasRunning, isRunning: status.isRunning, suffixChanged: suffixChanged) {
            case .publish?:
                await publishRoute(generation: generation)
            case .withdraw?:
                unpublishRoute()
            case .rebuild?:
                guard ownsRoute else { return }
                ClientLog.info("Tailnet", "Tailnet MagicDNS suffix changed; rebuilding tailnet connections")
                onRouteChange?()
            case nil:
                break
            }
        } catch {
            logger.error("LocalAPI status failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Outgoing TCP

    /// Opens a TCP connection to `host:port` through the node's userspace
    /// netstack (`tailscale_dial`) and returns the connected local socket. The
    /// caller owns it; closing it ends the tailnet connection.
    ///
    /// `tailscale_dial` blocks with no deadline; `BlockingSocketDial` bounds it.
    /// Throws `SSHPreflightFailure` or `CancellationError`.
    func dialTCP(host: String, port: UInt16, timeout: Duration) async throws -> Int32 {
        guard state == .running, let node else { throw SSHPreflightFailure.tailnetNotRunning }
        guard let handle = await node.tailscale else { throw SSHPreflightFailure.tailnetNotRunning }
        let address = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        return try await BlockingSocketDial.run(timeout: timeout) {
            var conn: Int32 = 0
            guard tailscale_dial(handle, "tcp", address, &conn) == 0 else {
                return .failure(.dialFailed(Self.lastError(handle)))
            }
            return .success(conn)
        }
    }

    nonisolated private static func lastError(_ handle: TailscaleHandle) -> String {
        var buffer = [UInt8](repeating: 0, count: 256)
        buffer.withUnsafeMutableBufferPointer { raw in
            raw.withMemoryRebound(to: CChar.self) { _ = tailscale_errmsg(handle, $0.baseAddress, $0.count) }
        }
        let bytes = buffer.prefix { $0 != 0 }
        let message = (String(bytes: bytes, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? "connection failed" : message
    }

    // MARK: - Transport route

    private func publishRoute(generation: UInt64) async {
        guard let node else { return }
        do {
            let loopback = try await node.loopback()
            guard generation == self.generation, status.isRunning else { return }
            guard let host = loopback.ip,
                  let port = loopback.port.flatMap(UInt16.init(exactly:)) else {
                fail(generation, "Tailscale returned an invalid proxy address.")
                return
            }
            let proxy = TunnelSOCKSProxy.tailnet(host: host, port: port, credential: loopback.proxyCredential)
            guard TunnelRoute.proxy(for: .tailnet) != proxy else { return }
            TunnelRoute.publish(proxy, generation: generation, for: .tailnet)
            ownsRoute = true
            ClientLog.info("Tailnet", "Published tailnet transport route")
            onRouteChange?()
        } catch {
            fail(generation, "Tailscale proxy is unavailable: \(error.localizedDescription)")
        }
    }

    private func unpublishRoute() {
        guard ownsRoute else { return }
        ownsRoute = false
        TunnelRoute.publish(nil, for: .tailnet)
        ClientLog.info("Tailnet", "Withdrew tailnet transport route")
        onRouteChange?()
    }
}

/// TailscaleKit's errors carry no descriptions, so they read as
/// "TailscaleError error 3". Most carry the Go-side message (`tailscale_errmsg`)
/// as details; show that.
extension TailscaleError: @retroactive LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .badInterfaceHandle: "The Tailscale node is not running."
        case .listenerClosed: "The Tailscale listener closed."
        case .invalidTimeout: "The Tailscale timeout is invalid."
        case .connectionClosed: "The Tailscale connection closed."
        case .readFailed: "Reading from Tailscale failed."
        case .shortWrite: "Tailscale could not send all of the data."
        case .invalidProxyAddress: "Tailscale returned an invalid proxy address."
        case .invalidControlURL: "The Tailscale control server address is invalid."
        case let .cannotFetchIps(details):
            Self.text(details) ?? "Tailscale could not read this device's tailnet addresses."
        case let .posixError(error, details):
            Self.text(details) ?? String(cString: strerror(error.code.rawValue))
        case let .unknownPosixError(code, details):
            Self.text(details) ?? "Tailscale failed with system error \(code)."
        case let .internalError(details):
            Self.text(details) ?? "Tailscale reported an internal error."
        @unknown default:
            "Tailscale reported an error."
        }
    }

    private static func text(_ details: String?) -> String? {
        guard let details = details?.trimmingCharacters(in: .whitespacesAndNewlines),
              !details.isEmpty else { return nil }
        return details
    }
}

/// Receives IPN bus notifications from TailscaleKit's MessageProcessor.
private actor TailnetBusConsumer: MessageConsumer {
    private let onEvent: @Sendable (TailnetBusEvent) -> Void
    private let onError: @Sendable (String) -> Void

    init(
        onEvent: @escaping @Sendable (TailnetBusEvent) -> Void,
        onError: @escaping @Sendable (String) -> Void
    ) {
        self.onEvent = onEvent
        self.onError = onError
    }

    func notify(_ notify: Ipn.Notify) {
        onEvent(TailnetBusEvent(
            state: notify.State.map(Self.backendState),
            browseToURL: notify.BrowseToURL,
            loginFinished: notify.LoginFinished != nil,
            errorMessage: notify.ErrMessage
        ))
    }

    func error(_ error: any Error) {
        onError(error.localizedDescription)
    }

    private static func backendState(_ state: Ipn.State) -> TailnetBackendState {
        switch state {
        case .NoState: .noState
        case .InUseOtherUser: .inUseOtherUser
        case .NeedsLogin: .needsLogin
        case .NeedsMachineAuth: .needsMachineAuth
        case .Stopped: .stopped
        case .Starting: .starting
        case .Running: .running
        @unknown default: .noState
        }
    }
}

/// TailscaleKit wrapper logs go to the unified log at debug level; Go backend
/// logs are dropped (no log fd), since they include peer and endpoint detail.
private struct TailnetLogSink: LogSink {
    var logFileHandle: Int32? { nil }

    func log(_ message: String) {
        logger.debug("\(message, privacy: .private)")
    }
}
#else
/// The Mac has no embedded node (`PlatformCapabilities.inAppTailnet`): it reaches
/// the tailnet through the Tailscale app, so a Tailscale name dials directly
/// (`SSHDial`) and Settings has no Tailscale page. The node is always off.
@MainActor @Observable
final class TailnetNodeController {
    static let shared = TailnetNodeController()

    let snapshot: TailnetStatusSnapshot? = nil
    var state: TailnetNodeState { .off }
    var onlinePeers: [TailnetPeer] { [] }
    @ObservationIgnored var onRouteChange: (@MainActor () -> Void)?

    func startIfEnabled() {}
    func startAtLaunchIfNeeded(pairedHosts: some Sequence<String>) {}
    func connect() {}
    func disconnect() async {}
    func restart() async {}
    func setControlURL(_ url: URL?) async {}
    func refresh() async {}
    #if DEBUG
    func applyPreviewSnapshot(_ snapshot: TailnetStatusSnapshot) {}
    #endif

    func waitUntilCurrentGenerationProxyReady(timeout: Duration = .seconds(20)) async throws {
        throw SSHPreflightFailure.tailnetNotRunning
    }

    func dialTCP(host: String, port: UInt16, timeout: Duration) async throws -> Int32 {
        throw SSHPreflightFailure.tailnetNotRunning
    }
}
#endif

extension TunnelSOCKSProxy {
    /// The embedded node's loopback proxy (TailscaleKit
    /// `TailscaleNode.loopback()`), always for the fixed `tsnet` SOCKS user.
    static func tailnet(host: String, port: UInt16, credential: String) -> Self {
        Self(host: host, port: port, username: "tsnet", credential: credential)
    }
}

extension TailnetNodeController {
    /// Shown in the Tailscale admin console; control de-duplicates repeats.
    nonisolated static let hostName = "oppi-ios"

    enum RouteUpdate: Equatable {
        /// The node started running: publish its proxy.
        case publish
        /// The node stopped running: withdraw its proxy.
        case withdraw
        /// The learned suffix changed under a running node (its first netmap
        /// after sign-in, say): the proxy stays, but which names it carries
        /// changed, so paired tailnet connections rebuild onto it.
        case rebuild
    }

    /// What one status read does to the published route.
    nonisolated static func routeUpdate(wasRunning: Bool, isRunning: Bool, suffixChanged: Bool) -> RouteUpdate? {
        switch (wasRunning, isRunning) {
        case (false, true): .publish
        case (true, false): .withdraw
        case (true, true): suffixChanged ? .rebuild : nil
        case (false, false): nil
        }
    }
}
