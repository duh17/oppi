import Foundation
import Security
import Testing
@testable import Oppi

/// Tests for `ServerStore` CRUD operations.
///
/// Uses a test-scoped `ServerStore` for each test, but note that Keychain
/// operations are real (process-scoped). We clean up after ourselves.
@Suite("ServerStore", .serialized)
@MainActor
struct ServerStoreTests {

    // MARK: - Add / Update

    @Test func addServerFromCredentials() {
        let store = makeCleanStore()
        defer { cleanupKeychain(store) }

        let server = store.addOrUpdate(from: makeTestCredentials(host: "test-host", name: "test-host", fingerprint: "sha256:add-test"))
        #expect(server != nil)
        #expect(store.servers.count == 1)
        #expect(store.servers[0].name == "test-host")
        #expect(store.servers[0].id == "sha256:add-test")
    }

    @Test func addServerWithoutFingerprintReturnsNil() {
        let store = makeCleanStore()
        let server = store.addOrUpdate(from: ServerCredentials(
            host: "localhost", port: 7749, token: "sk_t", name: "local"
        ))
        #expect(server == nil)
        #expect(store.servers.isEmpty)
    }

    @Test func addServerAssignsIncrementingSortOrder() {
        let store = makeCleanStore()
        defer { cleanupKeychain(store) }

        store.addOrUpdate(from: makeTestCredentials(host: "test-host", name: "test-host", fingerprint: "sha256:first"))
        store.addOrUpdate(from: makeTestCredentials(host: "test-host", name: "test-host", fingerprint: "sha256:second"))
        #expect(store.servers[0].sortOrder == 0)
        #expect(store.servers[1].sortOrder == 1)
    }

    @Test func rePairUpdatesCredentialsPreservesMetadata() {
        let store = makeCleanStore()
        defer { cleanupKeychain(store) }

        // Initial pair
        _ = store.addOrUpdate(from: ServerCredentials(
            host: "old-host.local", port: 7749, token: "sk_old", name: "studio",
            serverFingerprint: "sha256:repair-test"
        ))
        let originalAddedAt = store.servers[0].addedAt

        // Re-pair with same fingerprint, new credentials
        _ = store.addOrUpdate(from: ServerCredentials(
            host: "new-host.ts.net", port: 8080, token: "sk_new", name: "studio-v2",
            serverFingerprint: "sha256:repair-test"
        ))

        #expect(store.servers.count == 1)
        #expect(store.servers[0].host == "new-host.ts.net")
        #expect(store.servers[0].port == 8080)
        #expect(store.servers[0].token == "sk_new")
        // Preserved
        #expect(store.servers[0].addedAt == originalAddedAt)
        #expect(store.servers[0].sortOrder == 0)
    }

    // MARK: - Remove

    @Test func removeServer() {
        let store = makeCleanStore()
        defer { cleanupKeychain(store) }

        store.addOrUpdate(from: makeTestCredentials(host: "test-host", name: "test-host", fingerprint: "sha256:remove-a"))
        store.addOrUpdate(from: makeTestCredentials(host: "test-host", name: "test-host", fingerprint: "sha256:remove-b"))
        #expect(store.servers.count == 2)

        store.remove(id: "sha256:remove-a")
        #expect(store.servers.count == 1)
        #expect(store.servers[0].id == "sha256:remove-b")
    }

    @Test func removeNonexistentServerIsNoOp() {
        let store = makeCleanStore()
        store.remove(id: "sha256:doesnt-exist")
        #expect(store.servers.isEmpty)
    }

    // MARK: - Lookups

    @Test func lookupById() {
        let store = makeCleanStore()
        defer { cleanupKeychain(store) }

        store.addOrUpdate(from: makeTestCredentials(host: "test-host", name: "test-host", fingerprint: "sha256:lookup-test"))
        #expect(store.server(for: "sha256:lookup-test") != nil)
        #expect(store.server(for: "sha256:nope") == nil)
    }

    @Test func lookupByHostPort() {
        let store = makeCleanStore()
        defer { cleanupKeychain(store) }

        store.addOrUpdate(from: ServerCredentials(
            host: "studio.ts.net", port: 7749, token: "sk_t", name: "studio",
            serverFingerprint: "sha256:hostport-test"
        ))

        #expect(store.server(forHost: "studio.ts.net", port: 7749) != nil)
        #expect(store.server(forHost: "studio.ts.net", port: 9999) == nil)
        #expect(store.server(forHost: "mini.ts.net", port: 7749) == nil)
    }

    @Test func leftoverDtPersistAfterMigrateKeepsInMemoryReplacement() throws {
        let store = makeCleanStore()
        defer { cleanupKeychain(store) }

        let leftoverCreds = ServerCredentials(
            host: "pairing.example.test",
            port: 7749,
            token: "dt_leftover",
            name: "Studio",
            scheme: .https,
            serverFingerprint: "sha256:store-leftover-dt"
        )
        let leftover = try #require(PairedServer(from: leftoverCreds))
        try store.persistServer(leftover)

        let replacement = DeviceCredential(
            deviceId: "dev_1",
            accessToken: "at_replacement",
            expiresAt: 2_000_000,
            refreshChallenge: nil
        )
        try store.persistServer(try #require(PairedServer(from: leftoverCreds.withDeviceCredential(replacement))))

        // A stale leftover writer must not restore revoked dt_ in memory.
        try store.persistServer(leftover)

        let current = try #require(store.server(for: leftover.id))
        #expect(current.deviceCredential?.accessToken == "at_replacement")
        #expect(current.token.isEmpty)
        #expect(current.credentials.effectiveAccessToken == "at_replacement")
    }

    @Test func userInitiatedRepairAdoptsFreshDeviceToken() throws {
        let store = makeCleanStore()
        defer { cleanupKeychain(store) }

        let leftoverCreds = ServerCredentials(
            host: "pairing.example.test",
            port: 7749,
            token: "dt_leftover",
            name: "Studio",
            scheme: .https,
            serverFingerprint: "sha256:store-repair-dt"
        )
        let leftover = try #require(PairedServer(from: leftoverCreds))
        try store.persistServer(leftover)

        let replacement = DeviceCredential(
            deviceId: "dev_1",
            accessToken: "at_replacement",
            expiresAt: 2_000_000,
            refreshChallenge: nil
        )
        try store.persistServer(try #require(PairedServer(from: leftoverCreds.withDeviceCredential(replacement))))

        store.addOrUpdate(
            try #require(PairedServer(from: leftoverCreds.withAuthToken("dt_fresh_pair"))),
            replacingStoredDeviceCredential: true
        )

        let current = try #require(store.server(for: leftover.id))
        #expect(current.deviceCredential == nil)
        #expect(current.token == "dt_fresh_pair")
        #expect(current.credentials.effectiveAccessToken == "dt_fresh_pair")
    }

    // MARK: - Load state

    /// A launch while the device is locked cannot read the Keychain. The store
    /// reports that instead of an empty pairing list, and refuses every write
    /// that would shrink the paired-server index.
    @Test func unreadableKeychainLeavesStoreUnavailableAndIndexUntouched() throws {
        let keptIds = ["sha256:locked-kept-a", "sha256:locked-kept-b"]
        let newId = "sha256:locked-new"
        let restoreIndex = replacePairedServerIndex(with: keptIds)
        defer {
            KeychainService.deleteServer(id: newId)
            restoreIndex()
        }

        let store = ServerStore(loadServers: {
            throw PairedServerKeychain.ReadFailed(status: errSecInteractionNotAllowed)
        })
        store.load()

        #expect(store.loadState == .unavailable)
        #expect(store.servers.isEmpty)

        let server = try #require(PairedServer(from: makeTestCredentials(
            host: "test-host", name: "test-host", fingerprint: newId
        )))
        #expect(throws: (any Error).self) { try store.persistServer(server) }
        store.addOrUpdate(server)
        store.remove(id: keptIds[0])

        #expect(store.servers.isEmpty)
        #expect(SharedConstants.sharedDefaults.stringArray(forKey: SharedConstants.pairedServerIdsKey) == keptIds)
        #expect(UserDefaults.standard.stringArray(forKey: SharedConstants.pairedServerIdsKey) == keptIds)
    }

    @Test func storeLoadsAfterAnUnavailableRead() throws {
        let server = try #require(PairedServer(from: makeTestCredentials(
            host: "test-host", name: "test-host", fingerprint: "sha256:unlock-later"
        )))
        var keychainReadable = false
        let store = ServerStore(loadServers: {
            guard keychainReadable else {
                throw PairedServerKeychain.ReadFailed(status: errSecInteractionNotAllowed)
            }
            return .init(records: [server], unreadableIds: [])
        })

        store.load()
        #expect(store.loadState == .unavailable)

        keychainReadable = true
        store.load()
        #expect(store.loadState == .loaded)
        #expect(store.servers.map(\.id) == [server.id])
    }

    /// The Keychain write comes first. When it fails the store still shows the
    /// icon the Keychain has, so what the Badge page marks is what a relaunch loads.
    @Test func aFailedBadgeSaveKeepsTheOldIconInMemoryAndPersisted() throws {
        var server = try #require(PairedServer(from: makeTestCredentials(
            host: "test-host", name: "test-host", fingerprint: "sha256:badge-write"
        )))
        server.badgeIcon = .cloud
        let keychain = FakeServerKeychain(records: [server])
        let store = ServerStore(loadServers: keychain.load, saveServer: keychain.save)
        store.load()

        keychain.failsWrites = true
        #expect(throws: FakeServerKeychain.WriteFailed.self) {
            try store.setBadgeIcon(id: server.id, to: .laptop)
        }

        #expect(store.server(for: server.id)?.badgeIcon == .cloud)
        #expect(keychain.records[server.id]?.badgeIcon == .cloud)

        keychain.failsWrites = false
        try store.setBadgeIcon(id: server.id, to: .laptop)

        #expect(store.server(for: server.id)?.badgeIcon == .laptop)
        #expect(keychain.records[server.id]?.badgeIcon == .laptop)
    }

    /// A server whose record could not be read is still paired. Writes for
    /// the readable servers keep it in the index, at its place, so it loads
    /// again (in the same order) once its record reads.
    @Test func unreadableRecordStaysInTheIndexAcrossWrites() throws {
        let unreadableId = "sha256:unreadable-kept"
        let readable = try #require(PairedServer(from: makeTestCredentials(
            host: "readable-host", name: "readable-host", fingerprint: "sha256:readable-kept"
        )))
        let added = try #require(PairedServer(from: makeTestCredentials(
            host: "added-host", name: "added-host", fingerprint: "sha256:added-later"
        )))
        let restoreIndex = replacePairedServerIndex(with: [unreadableId, readable.id])
        defer {
            KeychainService.deleteServer(id: added.id)
            restoreIndex()
        }

        let store = ServerStore(loadServers: {
            .init(records: [readable], unreadableIds: [unreadableId])
        })
        store.load()
        #expect(store.loadState == .loaded)
        #expect(store.servers.map(\.id) == [readable.id])

        try store.persistServer(added)

        let expected = [unreadableId, readable.id, added.id]
        #expect(SharedConstants.sharedDefaults.stringArray(forKey: SharedConstants.pairedServerIdsKey) == expected)
        #expect(UserDefaults.standard.stringArray(forKey: SharedConstants.pairedServerIdsKey) == expected)
    }

    /// A record this build cannot decode hides that server only. The unreleased
    /// Mac app saved its own Mac's server as `scheme: "unix"`, a socket path with
    /// no network address, in the Keychain group and index the iPad app on that Mac
    /// shares. The other servers stay listed and stored through later writes, and
    /// pairing that server again brings it back.
    @Test func aRecordWithAnUnknownSchemeHidesOnlyItself() throws {
        func server(_ name: String) throws -> PairedServer {
            try #require(PairedServer(from: makeTestCredentials(host: name, name: name, fingerprint: "sha256:mixed-\(name)")))
        }
        let first = try server("first"), second = try server("second"), added = try server("added")
        let local = try server("local")
        let localAccount = "\(SharedConstants.serverAccountPrefix)\(local.id)"
        let scope = KeychainService.GenericPasswordScope(
            service: SharedConstants.keychainService,
            accessGroup: SharedConstants.keychainAccessGroup,
            accessibility: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        )
        let restoreIndex = replacePairedServerIndex(with: [first.id, local.id, second.id])
        defer {
            for id in [first.id, second.id, added.id, local.id] { KeychainService.deleteServer(id: id) }
            restoreIndex()
        }
        for (order, var saved) in [first, second].enumerated() {
            saved.sortOrder = order
            try KeychainService.saveServer(saved)
        }
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(local)) as? [String: Any])
        json["scheme"] = "unix"
        json["host"] = "/Users/sam/.config/oppi/run/oppi.sock"
        json["port"] = 0
        try KeychainService.upsertGenericPassword(
            JSONSerialization.data(withJSONObject: json), account: localAccount, in: scope
        )

        let store = ServerStore()
        store.load()
        #expect(store.loadState == .loaded)
        #expect(store.servers.map(\.id) == [first.id, second.id])

        try store.persistServer(added)
        try store.setBadgeIcon(id: first.id, to: .cloud)
        let relaunched = ServerStore()
        relaunched.load()
        #expect(relaunched.servers.map(\.id) == [first.id, second.id, added.id])
        #expect(relaunched.server(for: first.id)?.badgeIcon == .cloud)
        #expect(try KeychainService.readGenericPassword(account: localAccount, in: scope) != nil, "a skipped record is not deleted")

        try relaunched.persistServer(local)
        let repaired = ServerStore()
        repaired.load()
        #expect(Set(repaired.servers.map(\.id)) == [first.id, second.id, added.id, local.id])
        #expect(repaired.server(for: local.id)?.host == "local")
    }

    // MARK: - Helpers

    /// Sets both paired-server indexes; the returned closure restores them.
    private func replacePairedServerIndex(with ids: [String]) -> () -> Void {
        let key = SharedConstants.pairedServerIdsKey
        let shared = SharedConstants.sharedDefaults.stringArray(forKey: key)
        let standard = UserDefaults.standard.stringArray(forKey: key)
        SharedConstants.sharedDefaults.set(ids, forKey: key)
        UserDefaults.standard.set(ids, forKey: key)
        return {
            SharedConstants.sharedDefaults.set(shared, forKey: key)
            UserDefaults.standard.set(standard, forKey: key)
        }
    }

    private func makeCleanStore() -> ServerStore {
        // Clear any leftover state from previous test runs.
        UserDefaults.standard.removeObject(forKey: "pairedServerIds")
        KeychainService.deleteAllServers()
        let store = ServerStore()
        store.load()
        return store
    }

    private func cleanupKeychain(_ store: ServerStore) {
        for server in store.servers {
            KeychainService.deleteServer(id: server.id)
        }
        UserDefaults.standard.removeObject(forKey: "pairedServerIds")
    }
}

/// A Keychain stand-in whose writes can be made to fail.
@MainActor
private final class FakeServerKeychain {
    struct WriteFailed: Error {}

    private(set) var records: [String: PairedServer]
    var failsWrites = false

    init(records: [PairedServer]) {
        self.records = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
    }

    func load() -> PairedServerKeychain.Read<PairedServer> {
        .init(records: Array(records.values), unreadableIds: [])
    }

    func save(_ server: PairedServer, replacingStoredDeviceCredential: Bool) throws {
        if failsWrites { throw WriteFailed() }
        records[server.id] = server
    }
}
