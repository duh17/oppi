import Foundation
import OSLog
import UIKit

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "LocalPairing")

/// Remembers server identity fingerprints that the user explicitly removed or
/// whose local pairing was revoked, so automatic launch/foreground discovery
/// never silently undoes a revocation or removal.
final class LocalServerDeclinedStore: @unchecked Sendable {
    #if DEBUG
    private static let debugQASuiteName = "oppi.debug.local-qa"
    #endif

    static let shared: LocalServerDeclinedStore = {
        #if DEBUG
        if LocalServerSocketPath.debugDataDirOverride() != nil,
           let ephemeral = UserDefaults(suiteName: debugQASuiteName) {
            ephemeral.removePersistentDomain(forName: debugQASuiteName)
            return LocalServerDeclinedStore(defaults: ephemeral)
        }
        #endif
        return LocalServerDeclinedStore()
    }()
    static let defaultsKey = "oppi.localServer.declinedFingerprints"

    private let lock = NSLock()
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func declinedFingerprints() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(defaults.stringArray(forKey: Self.defaultsKey) ?? [])
    }

    func isDeclined(_ fingerprint: String) -> Bool {
        let normalized = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }
        return declinedFingerprints().contains(normalized)
    }

    func markDeclined(_ fingerprint: String) {
        let normalized = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        var current = Set(defaults.stringArray(forKey: Self.defaultsKey) ?? [])
        current.insert(normalized)
        defaults.set(Array(current).sorted(), forKey: Self.defaultsKey)
    }

    func clearDeclined(_ fingerprint: String) {
        let normalized = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        var current = Set(defaults.stringArray(forKey: Self.defaultsKey) ?? [])
        current.remove(normalized)
        defaults.set(Array(current).sorted(), forKey: Self.defaultsKey)
    }
}

enum LocalServerPairingError: LocalizedError, Equatable {
    case serverNotRunning
    case serverUpdateRequired
    case ownerTokenMissing
    case serverIdentityMissing
    case fingerprintMismatch
    case enrollmentRevoked
    case keyConflict
    case connectionFailed

    var errorDescription: String? {
        switch self {
        case .serverNotRunning:
            String(localized: "Oppi server is not running on this Mac.")
        case .serverUpdateRequired:
            String(localized: "Update the Oppi server on this Mac to connect locally.")
        case .ownerTokenMissing:
            String(localized: "Could not read the local server's owner token from ~/.config/oppi/config.json.")
        case .serverIdentityMissing:
            String(localized: "Local server identity key is missing or unreadable.")
        case .fingerprintMismatch:
            String(localized: "Local server identity fingerprint did not match during enrollment.")
        case .enrollmentRevoked:
            String(localized: "This Mac's local device key was revoked.")
        case .keyConflict:
            String(localized: "This device key is already enrolled on the server using another pairing method.")
        case .connectionFailed:
            String(localized: "Could not connect to the local server after enrollment.")
        }
    }
}

/// Discovers a same-Mac Oppi server over its owner Unix socket and enrolls
/// this Mac app as a normal P-256 device without QR/code/approval.
///
/// Security invariants:
/// - Folder and socket ownership checks (`LocalSocketTrust.verify`) run before
///   any file is read and on every HTTP/WebSocket connect.
/// - The server's identity fingerprint is read from `<dataDir>/identity_ed25519.pub`
///   so declined/existing state is checked BEFORE reading `config.json`.
/// - The owner `sk_` token is read from `<dataDir>/config.json` only when enrolling,
///   sent strictly to `POST /auth/local-enroll`, never sent to `/server/info`, never
///   stored/logged/cached, and never used as a CLI-style fallback on older servers.
/// - Local enrollment uses a dedicated per-server Secure Enclave / Keychain key
///   (`oppi.device-key.local.<serverFingerprint>`), separate from remote servers.
@MainActor
final class LocalServerPairingService {
    static let shared = LocalServerPairingService()

    enum Status: Equatable {
        case connected(serverName: String)
        case disconnected(serverName: String)
        case revoked(serverName: String)
        case notConnected
    }

    enum Notice: Equatable {
        case revokedPreviousRemote
        case serverUpdateRequired

        var message: String {
            switch self {
            case .revokedPreviousRemote:
                String(localized: "Connected locally and revoked this Mac's previous remote pairing.")
            case .serverUpdateRequired:
                LocalServerPairingError.serverUpdateRequired.errorDescription ?? ""
            }
        }
    }

    private let declinedStore: LocalServerDeclinedStore
    private let keyProvider: DeviceKeyProvider
    private let makeEnrollClient: (URL) -> APIClient
    private let addServerReadyHandler: @MainActor (ConnectionCoordinator, PairedServer, Bool) async -> ServerPairingOutcome
    private let isPlatformSupported: () -> Bool
    private var inFlightDiscovery: Task<PairedServer?, Never>?

    /// Structured user-visible notice from the most recent local connection action.
    private(set) var notice: Notice?

    /// Text of `notice` when applicable to `status`, preventing stale success notices
    /// from displaying over revoked or not-connected states.
    func visibleNotice(for status: Status) -> String? {
        guard let notice else { return nil }
        switch notice {
        case .revokedPreviousRemote:
            if case .connected = status { return notice.message }
            return nil
        case .serverUpdateRequired:
            if case .connected = status { return nil }
            return notice.message
        }
    }

    func clearNotice() {
        notice = nil
    }

    func markDeclined(_ fingerprint: String) {
        declinedStore.markDeclined(fingerprint)
        notice = nil
    }

    init(
        declinedStore: LocalServerDeclinedStore = .shared,
        keyProvider: DeviceKeyProvider = .shared,
        makeEnrollClient: @escaping (URL) -> APIClient = { baseURL in
            APIClient(baseURL: baseURL, token: "")
        },
        addServerReadyHandler: @escaping @MainActor (ConnectionCoordinator, PairedServer, Bool) async -> ServerPairingOutcome = { coordinator, server, switchTo in
            await coordinator.addServerReady(server, switchTo: switchTo)
        },
        isPlatformSupported: @escaping () -> Bool = { PlatformCapabilities.localUnixSocketPairing }
    ) {
        self.declinedStore = declinedStore
        self.keyProvider = keyProvider
        self.makeEnrollClient = makeEnrollClient
        self.addServerReadyHandler = addServerReadyHandler
        self.isPlatformSupported = isPlatformSupported
    }

    /// Automatic launch/foreground discovery. Coalesces concurrent calls and
    /// skips servers whose fingerprint was declined/removed/revoked.
    @discardableResult
    func discoverAndEnrollIfNeeded(
        coordinator: ConnectionCoordinator,
        navigation: SceneNavigation? = nil,
        dataDir: String? = nil
    ) async -> PairedServer? {
        guard isPlatformSupported() else { return nil }
        if let inFlightDiscovery {
            return await inFlightDiscovery.value
        }
        let task = Task<PairedServer?, Never> { @MainActor in
            await self.performAutomaticDiscovery(
                coordinator: coordinator,
                navigation: navigation,
                dataDir: dataDir
            )
        }
        inFlightDiscovery = task
        let result = await task.value
        inFlightDiscovery = nil
        return result
    }

    /// User-initiated "Connect to this Mac's server" from Settings.
    /// Waits for any in-flight automatic discovery, reuses the per-server local
    /// key when it is still active on the server, rotates and commits a new key
    /// ONLY if enrollment is refused as revoked, clears the declined flag only
    /// after enrollment and connection succeed, and revokes any previous
    /// phone-style pairing for this Mac on that server.
    @discardableResult
    func connectManually(
        coordinator: ConnectionCoordinator,
        navigation: SceneNavigation? = nil,
        dataDir: String? = nil
    ) async throws -> PairedServer {
        if let inFlight = inFlightDiscovery {
            _ = await inFlight.value
        }
        notice = nil
        let resolvedDataDir = dataDir ?? LocalServerSocketPath.defaultDataDir()
        let socketPath = try LocalServerSocketPath.resolve(dataDir: resolvedDataDir)

        do {
            try LocalSocketTrust.verify(socketPath: socketPath)
        } catch LocalSocketTrustError.notRunning {
            throw LocalServerPairingError.serverNotRunning
        }

        guard let baseURL = UnixSocketURL.baseURL(socketPath: socketPath) else {
            throw LocalServerPairingError.serverNotRunning
        }

        let fingerprint: String
        do {
            fingerprint = try LocalServerIdentity.readFingerprint(dataDir: resolvedDataDir)
        } catch {
            throw LocalServerPairingError.serverIdentityMissing
        }

        let existingRemoteDeviceId = Self.existingNonLocalDeviceId(
            for: fingerprint,
            in: coordinator.serverStore
        )

        let ownerToken = try Self.readOwnerTokenAfterTrustCheck(
            dataDir: resolvedDataDir,
            socketPath: socketPath
        )
        let unauthClient = makeEnrollClient(baseURL)
        let deviceName = Self.localDeviceName()
        let enrolled: ResolvedLocalEnrollment
        do {
            let existingKey = try keyProvider.loadOrCreateLocal(serverFingerprint: fingerprint)
            enrolled = try await Self.enrollAndProveKeyIfNeeded(
                client: unauthClient,
                ownerToken: ownerToken,
                deviceName: deviceName,
                deviceKey: existingKey,
                expectedFingerprint: fingerprint
            )
        } catch LocalServerPairingError.enrollmentRevoked {
            // Rotate ONLY when the existing local key was revoked on the server,
            // and commit the candidate key to Keychain only after enrollment succeeds.
            let candidate = try keyProvider.prepareRotatedLocalKey(serverFingerprint: fingerprint)
            enrolled = try await Self.enrollAndProveKeyIfNeeded(
                client: unauthClient,
                ownerToken: ownerToken,
                deviceName: deviceName,
                deviceKey: candidate.key,
                expectedFingerprint: fingerprint
            )
            try keyProvider.commitRotatedLocalKey(candidate, serverFingerprint: fingerprint)
        }

        guard let pairedServer = Self.makePairedServer(
            enrolled: enrolled,
            socketPath: socketPath,
            sortOrder: coordinator.serverStore.servers.count
        ) else {
            throw LocalServerPairingError.serverIdentityMissing
        }
        let outcome = await addServerReadyHandler(coordinator, pairedServer, true)
        guard outcome != .failed else {
            throw LocalServerPairingError.connectionFailed
        }

        // Only clear declined after enrollment AND connection succeed so a failed
        // manual attempt never re-enables automatic discovery behind the user's back.
        declinedStore.clearDeclined(fingerprint)

        await revokePreviousRemoteDeviceIfNeeded(
            oldDeviceId: existingRemoteDeviceId,
            newDeviceId: enrolled.deviceId,
            serverId: pairedServer.id,
            coordinator: coordinator
        )

        if let navigation {
            navigation.recordChosenServer(pairedServer.id)
            navigation.app.showOnboarding = false
        }
        await coordinator.refreshServer(pairedServer.id, force: true)
        return coordinator.serverStore.server(for: pairedServer.id) ?? pairedServer
    }

    /// Current local Unix-socket server status for `MacServerSettingsViewController`.
    func status(in coordinator: ConnectionCoordinator) -> Status {
        let localServer: PairedServer? = {
            if let activeId = coordinator.activeServerId,
               let active = coordinator.serverStore.server(for: activeId),
               active.resolvedScheme == .unix {
                return active
            }
            return coordinator.serverStore.servers.last(where: { $0.resolvedScheme == .unix })
        }()
        guard let localServer else {
            return .notConnected
        }
        guard let connection = coordinator.connection(for: localServer.id) else {
            return .disconnected(serverName: localServer.name)
        }
        if connection.devicePairing == .rejected {
            if connection.rejectedCode == "unknown_device" {
                return .disconnected(serverName: localServer.name)
            }
            return .revoked(serverName: localServer.name)
        }
        switch connection.availability {
        case .connected:
            return .connected(serverName: localServer.name)
        case .unpaired:
            return .revoked(serverName: localServer.name)
        case .offline, .reconnecting, .waking, .wireGuardUnavailable:
            return .disconnected(serverName: localServer.name)
        }
    }

    private func performAutomaticDiscovery(
        coordinator: ConnectionCoordinator,
        navigation: SceneNavigation?,
        dataDir: String?
    ) async -> PairedServer? {
        guard coordinator.serverStore.loadState == .loaded else { return nil }
        let resolvedDataDir = dataDir ?? LocalServerSocketPath.defaultDataDir()
        let socketPath: String
        do {
            socketPath = try LocalServerSocketPath.resolve(dataDir: resolvedDataDir)
            try LocalSocketTrust.verify(socketPath: socketPath)
        } catch let trustError as LocalSocketTrustError {
            if trustError.isSecurityViolation {
                logger.error("Local socket trust check failed: \(trustError.localizedDescription, privacy: .public)")
            }
            return nil
        } catch {
            return nil
        }

        // Read the server's public identity fingerprint before touching config.json.
        let fingerprint: String
        do {
            fingerprint = try LocalServerIdentity.readFingerprint(dataDir: resolvedDataDir)
        } catch {
            logger.debug("Local server identity key unavailable: \(error.localizedDescription, privacy: .public)")
            return nil
        }

        // Respect prior user removal or server-side revocation before reading config.json.
        if declinedStore.isDeclined(fingerprint) {
            return nil
        }

        // Fast path: already paired locally to this server fingerprint & socket path.
        // If the connection was rejected with `unknown_device` (e.g., server data reset)
        // and not declined, fall through to re-enroll cleanly.
        if let existing = coordinator.serverStore.server(for: fingerprint),
           existing.resolvedScheme == .unix,
           existing.host == socketPath {
            let connection = coordinator.connection(for: existing.id)
            if connection?.devicePairing != .rejected {
                return existing
            }
            if connection?.rejectedCode != "unknown_device" {
                return nil
            }
        }

        guard let baseURL = UnixSocketURL.baseURL(socketPath: socketPath) else { return nil }

        let existingRemoteDeviceId = Self.existingNonLocalDeviceId(
            for: fingerprint,
            in: coordinator.serverStore
        )

        let ownerToken: String
        do {
            ownerToken = try Self.readOwnerTokenAfterTrustCheck(
                dataDir: resolvedDataDir,
                socketPath: socketPath
            )
        } catch {
            logger.debug("Local server config token unavailable: \(error.localizedDescription, privacy: .public)")
            return nil
        }

        do {
            let deviceKey = try keyProvider.loadOrCreateLocal(serverFingerprint: fingerprint)
            let unauthClient = makeEnrollClient(baseURL)
            let enrolled = try await Self.enrollAndProveKeyIfNeeded(
                client: unauthClient,
                ownerToken: ownerToken,
                deviceName: Self.localDeviceName(),
                deviceKey: deviceKey,
                expectedFingerprint: fingerprint
            )

            let hadNoServers = coordinator.serverStore.servers.isEmpty
            let activeIsSameLocalSocket: Bool = {
                guard let activeId = coordinator.activeServerId,
                      let activeServer = coordinator.serverStore.server(for: activeId) else {
                    return false
                }
                return activeServer.resolvedScheme == .unix && activeServer.host == socketPath
            }()
            let shouldSwitch = hadNoServers
                || coordinator.activeServerId == nil
                || coordinator.activeServerId == enrolled.serverFingerprint
                || activeIsSameLocalSocket
            guard let pairedServer = Self.makePairedServer(
                enrolled: enrolled,
                socketPath: socketPath,
                sortOrder: coordinator.serverStore.servers.count
            ) else {
                return nil
            }
            let outcome = await addServerReadyHandler(coordinator, pairedServer, shouldSwitch)
            guard outcome != .failed else {
                logger.warning("Local server enrolled but failed to connect over socket")
                return nil
            }
            if notice == .serverUpdateRequired {
                notice = nil
            }

            await revokePreviousRemoteDeviceIfNeeded(
                oldDeviceId: existingRemoteDeviceId,
                newDeviceId: enrolled.deviceId,
                serverId: pairedServer.id,
                coordinator: coordinator
            )

            if let navigation, shouldSwitch || navigation.app.showOnboarding {
                navigation.recordChosenServer(pairedServer.id)
                navigation.app.showOnboarding = false
            }
            logger.info("Automatically enrolled this Mac with local Oppi server \(enrolled.serverName, privacy: .public)")
            return coordinator.serverStore.server(for: pairedServer.id) ?? pairedServer
        } catch LocalServerPairingError.enrollmentRevoked {
            declinedStore.markDeclined(fingerprint)
            notice = nil
            logger.warning("Local device key is revoked on server; marking local server declined")
            return nil
        } catch LocalServerPairingError.serverUpdateRequired {
            notice = .serverUpdateRequired
            logger.warning("Local server does not support /auth/local-enroll (404); server update required")
            return nil
        } catch {
            logger.warning("Local server auto-enrollment failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private struct ResolvedLocalEnrollment {
        let deviceId: String
        let accessToken: String
        let expiresAt: Int
        let refreshChallenge: DeviceAuthChallenge?
        let serverFingerprint: String
        let serverName: String
    }

    private static func enrollAndProveKeyIfNeeded(
        client: APIClient,
        ownerToken: String,
        deviceName: String,
        deviceKey: any DeviceKey,
        expectedFingerprint: String
    ) async throws -> ResolvedLocalEnrollment {
        let response: LocalEnrollResponse
        do {
            response = try await client.localEnroll(
                ownerToken: ownerToken,
                deviceName: deviceName,
                devicePublicKey: deviceKey.publicKey
            )
        } catch APIError.server(status: 404, _) {
            throw LocalServerPairingError.serverUpdateRequired
        } catch APIError.server(status: 403, message: let msg) where msg == "revoked" {
            throw LocalServerPairingError.enrollmentRevoked
        } catch APIError.server(status: 409, _) {
            throw LocalServerPairingError.keyConflict
        }

        guard response.serverFingerprint == expectedFingerprint else {
            throw LocalServerPairingError.fingerprintMismatch
        }

        if let accessToken = response.accessToken, let expiresAt = response.expiresAt {
            return ResolvedLocalEnrollment(
                deviceId: response.deviceId,
                accessToken: accessToken,
                expiresAt: expiresAt,
                refreshChallenge: response.refreshChallenge,
                serverFingerprint: response.serverFingerprint,
                serverName: response.serverName
            )
        }

        // Re-enroll of an already active local key returns no access token:
        // prove private-key possession by signing the returned challenge and
        // calling POST /auth/refresh over the socket (no owner token sent).
        let signature = try DeviceAuthSession.sign(
            challenge: response.refreshChallenge,
            key: deviceKey
        )
        let refreshed = try await client.refresh(
            deviceId: response.deviceId,
            nonce: response.refreshChallenge.nonce,
            signature: signature
        )
        return ResolvedLocalEnrollment(
            deviceId: response.deviceId,
            accessToken: refreshed.accessToken,
            expiresAt: refreshed.expiresAt,
            refreshChallenge: refreshed.refreshChallenge,
            serverFingerprint: response.serverFingerprint,
            serverName: response.serverName
        )
    }

    private static func existingNonLocalDeviceId(
        for serverFingerprint: String,
        in serverStore: ServerStore
    ) -> String? {
        guard let existing = serverStore.server(for: serverFingerprint),
              existing.resolvedScheme != .unix else {
            return nil
        }
        return existing.deviceCredential?.deviceId
    }

    private func revokePreviousRemoteDeviceIfNeeded(
        oldDeviceId: String?,
        newDeviceId: String,
        serverId: String,
        coordinator: ConnectionCoordinator
    ) async {
        guard let oldDeviceId, !oldDeviceId.isEmpty, oldDeviceId != newDeviceId else { return }
        guard let apiClient = coordinator.connection(for: serverId)?.apiClient else { return }
        do {
            try await apiClient.revokeAuthDevice(id: oldDeviceId)
            notice = .revokedPreviousRemote
            logger.info("Revoked previous remote device pairing \(oldDeviceId, privacy: .public) after local enrollment")
        } catch {
            logger.warning("Could not revoke previous remote device \(oldDeviceId, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func makePairedServer(
        enrolled: ResolvedLocalEnrollment,
        socketPath: String,
        sortOrder: Int
    ) -> PairedServer? {
        let credential = DeviceCredential(
            deviceId: enrolled.deviceId,
            accessToken: enrolled.accessToken,
            expiresAt: Int64(enrolled.expiresAt),
            refreshChallenge: enrolled.refreshChallenge
        )
        let credentials = ServerCredentials(
            host: socketPath,
            port: 0,
            token: "",
            name: enrolled.serverName,
            scheme: .unix,
            serverFingerprint: enrolled.serverFingerprint,
            tlsCertFingerprint: nil,
            deviceCredential: credential
        )
        return PairedServer(from: credentials, sortOrder: sortOrder)
    }

    /// Re-verify folder & socket ownership before reading `token` from `<dataDir>/config.json`.
    /// The `readData` seam lets tests verify `config.json` is never opened when trust fails.
    static func readOwnerTokenAfterTrustCheck(
        dataDir: String,
        socketPath: String,
        expectedUID: uid_t = getuid(),
        verifyPeer: Bool = true,
        readData: (String) throws -> Data = { try Data(contentsOf: URL(fileURLWithPath: $0)) }
    ) throws -> String {
        try LocalSocketTrust.verifyOwnership(socketPath: socketPath, expectedUID: expectedUID)
        if verifyPeer {
            try LocalSocketTrust.verifyPeerUID(socketPath: socketPath, expectedUID: expectedUID)
        }
        return try readOwnerToken(dataDir: dataDir, expectedUID: expectedUID, readData: readData)
    }

    /// Read `token` from `<dataDir>/config.json` after verifying file ownership.
    /// The returned token is strictly transient and never persisted by the app.
    static func readOwnerToken(
        dataDir: String,
        expectedUID: uid_t = getuid(),
        readData: (String) throws -> Data = { try Data(contentsOf: URL(fileURLWithPath: $0)) }
    ) throws -> String {
        struct ConfigFile: Decodable {
            let token: String?
        }
        let path = LocalServerSocketPath.configFilePath(dataDir: dataDir)
        try LocalSocketTrust.verifyOwnedFile(path: path, expectedUID: expectedUID)
        let data = try readData(path)
        let config = try JSONDecoder().decode(ConfigFile.self, from: data)
        guard let token = config.token?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            throw LocalServerPairingError.ownerTokenMissing
        }
        return token
    }

    /// This Mac's own host name, lowercased as device lists show it. `ProcessInfo.hostName` does
    /// reverse DNS on every interface address and can block the main actor for many seconds.
    nonisolated static func localHostName() -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN))
        guard gethostname(&buffer, buffer.count) == 0 else { return "" }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self).lowercased()
    }

    /// Clean Mac device name sent to `/auth/local-enroll`. The server derives
    /// the `" (this Mac)"` suffix from the `"local"` pairing method.
    static func localDeviceName(
        deviceName: String? = nil,
        hostName: String = localHostName()
    ) -> String {
        let rawDevice = (deviceName ?? UIDevice.current.name)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base: String
        if !rawDevice.isEmpty,
           rawDevice.caseInsensitiveCompare("iPad") != .orderedSame,
           rawDevice.caseInsensitiveCompare("iPhone") != .orderedSame {
            base = rawDevice
        } else {
            let trimmedHost = hostName.trimmingCharacters(in: .whitespacesAndNewlines)
            let strippedHost = trimmedHost.hasSuffix(".local")
                ? String(trimmedHost.dropLast(".local".count))
                : trimmedHost
            base = strippedHost.isEmpty ? "Mac" : strippedHost
        }
        let clipped = String(base.prefix(PairingDeviceName.maxLength)).trimmingCharacters(in: .whitespacesAndNewlines)
        return clipped.isEmpty ? "Mac" : clipped
    }
}
