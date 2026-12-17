import Foundation
import OSLog

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "ServerStore")

/// Manages the list of paired servers.
///
/// Pure data store — no networking, no health checks.
/// Persists via `KeychainService` (tokens) + UserDefaults (order/index).
///
/// The store does not read the Keychain when it is created: iOS can launch
/// Oppi in the background while the device is locked, when paired-server items
/// cannot be read. Launch calls `load()` once protected data is available.
@MainActor @Observable
final class ServerStore {
    enum LoadState: Equatable, Sendable {
        /// `load()` has not run.
        case unloaded
        /// The Keychain could not be read. `servers` is not the pairing list.
        case unavailable
        /// `servers` is the pairing list (possibly empty).
        case loaded
    }

    enum StoreError: LocalizedError, Equatable {
        case notLoaded

        var errorDescription: String? {
            "Paired servers are not loaded"
        }
    }

    private(set) var servers: [PairedServer] = [] {
        didSet { applyWireGuardBindings(from: oldValue) }
    }
    private(set) var loadState: LoadState = .unloaded
    /// Indexed servers whose Keychain record could not be read. They are
    /// still paired: index writes keep them, so a transient read failure
    /// cannot unpair them.
    @ObservationIgnored private var unreadableServerIds: [String] = []
    @ObservationIgnored private let loadServers: () throws -> PairedServerKeychain.Read<PairedServer>
    @ObservationIgnored private let saveServer: (PairedServer, _ replacingStoredDeviceCredential: Bool) throws -> Void
    #if DEBUG
    @ObservationIgnored private let inMemoryOnly: Bool
    #endif
    /// Optional built-in local host (e.g. "This iPhone" on iOS), set while its experiment
    /// is on (`setBuiltInServer`). Present in `servers` once loaded, never persisted to
    /// Keychain or the shared paired-server index, and never removed by `remove(id:)`.
    private(set) var builtInServer: PairedServer?
    /// Called after the servers' WireGuard bindings change: a server added or
    /// removed with one, or bound elsewhere. Its argument is the servers that
    /// stayed paired but whose route changed: bound differently, or sharing a
    /// host whose binding changed.
    @ObservationIgnored var onWireGuardBindingsChange: (@MainActor (_ reboundServerIds: [String]) -> Void)?

    init(
        loadServers: @escaping () throws -> PairedServerKeychain.Read<PairedServer> = KeychainService.loadServers,
        saveServer: @escaping (PairedServer, _ replacingStoredDeviceCredential: Bool) throws -> Void = {
            try KeychainService.saveServer($0, replacingStoredDeviceCredential: $1)
        }
    ) {
        self.loadServers = loadServers
        self.saveServer = saveServer
        #if DEBUG
        self.inMemoryOnly = false
        #endif
    }

    /// Paired servers, excluding any built-in device host. A Mac paired with its
    /// own local server over the Unix socket is a paired server and stays in.
    var pairedRemoteServers: [PairedServer] {
        guard let builtInId = builtInServer?.id else { return servers }
        return servers.filter { $0.id != builtInId }
    }

    /// Number of paired remote servers (excluding any built-in device host).
    var pairedRemoteServerCount: Int {
        pairedRemoteServers.count
    }

    #if DEBUG
    /// Isolated in-memory store for DEBUG QA runs targeting a throwaway
    /// `OPPI_LOCAL_DATA_DIR`, so live Keychain and UserDefaults are never touched.
    init(inMemoryOnlyForLocalQA: Bool) {
        self.inMemoryOnly = inMemoryOnlyForLocalQA
        self.loadServers = { PairedServerKeychain.Read(records: [], unreadableIds: []) }
        self.saveServer = { _, _ in }
    }
    #endif

    #if DEBUG
    /// Screenshot previews only: an in-memory server list that never touches the Keychain.
    func replaceServersForPreview(_ servers: [PairedServer]) {
        self.servers = servers
    }
    #endif

    /// Read the pairing list. A read failure leaves `servers` as it was and
    /// marks the store `.unavailable`; it never stands in for "no servers".
    /// One unreadable record is skipped; the others load.
    func load() {
        do {
            let read = try loadServers()
            var loaded = read.records.sorted { $0.sortOrder < $1.sortOrder }
            if let builtInServer, !loaded.contains(where: { $0.id == builtInServer.id }) {
                loaded.append(builtInServer)
            }
            servers = loaded
            unreadableServerIds = read.unreadableIds
            loadState = .loaded
        } catch {
            loadState = .unavailable
            logger.error("Paired servers unavailable: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Shows the built-in host as `server`, or takes it out of `servers` with nil. Only
    /// the list changes: nothing is persisted or deleted, so showing it again brings back
    /// the same host.
    func setBuiltInServer(_ server: PairedServer?) {
        let previousId = builtInServer?.id
        builtInServer = server
        if let previousId, previousId != server?.id {
            servers.removeAll { $0.id == previousId }
        }
        if let server, loadState == .loaded, !servers.contains(where: { $0.id == server.id }) {
            servers.append(server)
        }
    }

    // MARK: - CRUD

    /// Add a new paired server, or update an existing one's credentials
    /// (re-pair). Non-throwing UI convenience: a Keychain write failure is
    /// logged. Use `persistServer(_:)` when the caller must fail safely on a
    /// persistence failure (for example, a credential refresh).
    func addOrUpdate(
        _ server: PairedServer,
        replacingStoredDeviceCredential: Bool = false
    ) {
        do {
            try persistServer(
                server,
                replacingStoredDeviceCredential: replacingStoredDeviceCredential
            )
        } catch {
            logger.error("Failed to save server \(server.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Persist a paired server, throwing when the store is not loaded or the
    /// Keychain write fails.
    ///
    /// The record is written through BEFORE the in-memory list is mutated, so a
    /// caller that catches the error observes the previous durable state (no
    /// half-applied in-memory credential).
    func persistServer(
        _ server: PairedServer,
        replacingStoredDeviceCredential: Bool = false
    ) throws {
        try requireLoaded()
        let toSave: PairedServer
        if let idx = servers.firstIndex(where: { $0.id == server.id }) {
            var existing = servers[idx]
            existing.updateCredentials(
                from: server.credentials,
                replacingStoredDeviceCredential: replacingStoredDeviceCredential
            )
            toSave = existing
        } else {
            var newServer = server
            newServer.sortOrder = servers.count
            toSave = newServer
        }

        try saveServer(toSave, replacingStoredDeviceCredential)
        // Adopt Keychain's merged credential so a stale writer cannot restore
        // older auth in memory. An explicit re-pair may replace the stored identity.
        let persisted: PairedServer
        #if DEBUG
        if inMemoryOnly {
            persisted = toSave
        } else {
            persisted = try KeychainService.loadServer(id: toSave.id) ?? toSave
        }
        #else
        persisted = try KeychainService.loadServer(id: toSave.id) ?? toSave
        #endif

        if let idx = servers.firstIndex(where: { $0.id == persisted.id }) {
            servers[idx] = persisted
        } else if let builtInId = builtInServer?.id,
                  let builtInIndex = servers.firstIndex(where: { $0.id == builtInId }) {
            servers.insert(persisted, at: builtInIndex)
        } else {
            servers.append(persisted)
        }
        saveIndex()
    }

    // periphery:ignore - used by ServerStoreTests via @testable import
    /// Add or update from validated `ServerCredentials`.
    /// Returns the `PairedServer` (new or updated), or `nil` if credentials lack a fingerprint.
    @discardableResult
    func addOrUpdate(from credentials: ServerCredentials) -> PairedServer? {
        guard let server = PairedServer(from: credentials, sortOrder: servers.count) else {
            logger.error("Cannot add server: credentials missing fingerprint")
            return nil
        }
        addOrUpdate(server)
        return self.server(for: server.id)
    }

    /// Remove a paired server by ID.
    func remove(id: String) {
        guard loadState == .loaded else {
            logger.error("Refusing to remove server \(id.prefix(16), privacy: .public): paired servers not loaded")
            return
        }
        if id == builtInServer?.id {
            return
        }
        servers.removeAll { $0.id == id }
        unreadableServerIds.removeAll { $0 == id }
        #if DEBUG
        if !inMemoryOnly {
            KeychainService.deleteServer(id: id)
            saveIndex()
        }
        #else
        KeychainService.deleteServer(id: id)
        saveIndex()
        #endif
        logger.warning("Removed server \(id.prefix(16), privacy: .public)")
    }

    /// Update the badge icon for a server. Like `persistServer`, the Keychain
    /// write comes first: when it throws, `servers` still holds the old icon,
    /// the one a relaunch loads.
    func setBadgeIcon(id: String, to icon: ServerBadgeIcon) throws {
        try requireLoaded()
        guard let idx = servers.firstIndex(where: { $0.id == id }) else { return }
        var updated = servers[idx]
        updated.badgeIcon = icon
        if id == builtInServer?.id {
            builtInServer = updated
            servers[idx] = updated
            return
        }
        try saveServer(updated, false)
        servers[idx] = updated
    }

    /// Binds the server to a WireGuard profile, or to none with nil. Like
    /// `setBadgeIcon`, the Keychain write comes first.
    func setWireGuardProfile(id: String, to profileId: String?) throws {
        try requireLoaded()
        guard let idx = servers.firstIndex(where: { $0.id == id }) else { return }
        var updated = servers[idx]
        updated.wireGuardProfileId = profileId
        try saveServer(updated, false)
        servers[idx] = updated
    }

    /// Persist a device-credential refresh, merging against the latest stored
    /// Keychain record so a concurrent writer in another process cannot roll it back.
    @discardableResult
    func persistDeviceCredentialRefresh(
        id: String,
        expectedDeviceId: String,
        result: DeviceAuthRefreshResult
    ) throws -> DeviceCredential {
        try requireLoaded()
        guard let idx = servers.firstIndex(where: { $0.id == id }) else {
            throw KeychainCredentialMergeError.itemNotFound
        }
        #if DEBUG
        if inMemoryOnly {
            let incoming = DeviceCredential(
                deviceId: expectedDeviceId,
                accessToken: result.accessToken,
                expiresAt: Int64(result.expiresAt),
                refreshChallenge: result.refreshChallenge
            )
            let merged = servers[idx].deviceCredential.map { incoming.freshestMerge(with: $0) } ?? incoming
            servers[idx].deviceCredential = merged
            return merged
        }
        #endif
        let merged = try KeychainDeviceCredentialMerger.mergeRefresh(
            serverId: id,
            expectedDeviceId: expectedDeviceId,
            accessToken: result.accessToken,
            expiresAt: Int64(result.expiresAt),
            refreshChallenge: result.refreshChallenge
        )
        if let currentIdx = servers.firstIndex(where: { $0.id == id }) {
            servers[currentIdx].deviceCredential = merged
        }
        saveIndex()
        return merged
    }

    /// Keeps `TunnelRoute`'s host bindings in step with `servers`, so every
    /// transport to a bound server's host uses its tunnel, and reports the change.
    private func applyWireGuardBindings(from old: [PairedServer]) {
        func bindings(_ servers: [PairedServer]) -> [String: String] {
            Dictionary(
                servers.compactMap { server in
                    server.wireGuardProfileId.map { (TunnelRoute.bindingKey(forHost: server.host), $0) }
                },
                uniquingKeysWith: { first, _ in first }
            )
        }
        let before = bindings(old)
        let after = bindings(servers)
        guard before != after else { return }
        TunnelRoute.updateWireGuardBindings(
            removed: before.filter { after[$0.key] != $0.value },
            added: after.filter { before[$0.key] != $0.value }
        )
        // Routes are by host, so a server whose host changed binding takes the
        // new route even when its own binding did not change.
        let changedHosts = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }
        let oldBindings = Dictionary(old.map { ($0.id, $0.wireGuardProfileId) }, uniquingKeysWith: { first, _ in first })
        let rebound = servers.filter { server in
            guard let oldBinding = oldBindings[server.id] else { return false }
            return oldBinding != server.wireGuardProfileId
                || changedHosts.contains(TunnelRoute.bindingKey(forHost: server.host))
        }
        onWireGuardBindingsChange?(rebound.map(\.id))
    }

    /// Look up a server by fingerprint ID.
    func server(for id: String) -> PairedServer? {
        servers.first { $0.id == id }
    }

    /// Every paired server: the loaded ones and those whose record could not
    /// be read. Decide "is this server still paired?" here, never from
    /// `servers`, so an unreadable record is not treated as unpaired.
    var pairedServerIds: [String] {
        let loadedIds = servers.map(\.id)
        return loadedIds + unreadableServerIds.filter { !loadedIds.contains($0) }
    }

    func isPaired(_ id: String) -> Bool {
        server(for: id) != nil || unreadableServerIds.contains(id)
    }

    /// Look up which server owns a given host:port combination.
    func server(forHost host: String, port: Int) -> PairedServer? {
        servers.first { $0.host == host && $0.port == port }
    }

    // MARK: - Persistence

    /// Writes from a store that never read the pairing list would replace the
    /// durable index with a partial one and hide the other servers.
    private func requireLoaded() throws {
        guard loadState == .loaded else { throw StoreError.notLoaded }
    }

    /// Persist the ordered list of server IDs to both shared and standard UserDefaults.
    ///
    /// Shared suite: readable by widget extension for Live Activity intents.
    /// Standard: backward-compatible fallback.
    /// An unreadable server keeps its place in the index, after the nearest
    /// server that preceded it, so readers that take the index order see the
    /// same order once its record reads again.
    private func saveIndex() {
        #if DEBUG
        if inMemoryOnly { return }
        #endif
        guard loadState == .loaded else { return }
        let key = SharedConstants.pairedServerIdsKey
        let previous = SharedConstants.sharedDefaults.stringArray(forKey: key)
            ?? UserDefaults.standard.stringArray(forKey: key)
            ?? []
        let builtInId = builtInServer?.id
        var ids = servers.map(\.id).filter { $0 != builtInId }
        for id in unreadableServerIds where !ids.contains(id) {
            guard let position = previous.firstIndex(of: id) else {
                ids.append(id)
                continue
            }
            let anchor = previous[..<position].last { ids.contains($0) }
            let insertAt = anchor.flatMap { ids.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
            ids.insert(id, at: insertAt)
        }
        SharedConstants.sharedDefaults.set(ids, forKey: SharedConstants.pairedServerIdsKey)
        UserDefaults.standard.set(ids, forKey: SharedConstants.pairedServerIdsKey)
    }
}
