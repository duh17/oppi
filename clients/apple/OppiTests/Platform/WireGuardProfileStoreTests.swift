import Foundation
import Security
import Testing
@testable import Oppi

/// The WireGuard profile list: the Keychain item each profile is (under a
/// test-only service, so no test touches the app's items), and the store's
/// rules on top: a failed read is never an empty list, and a delete unbinds
/// the servers that used the profile first.
@Suite("WireGuardProfileStore", .serialized)
@MainActor
struct WireGuardProfileStoreTests {
    private static let configText = """
        [Interface]
        PrivateKey = \(Data(repeating: 3, count: 32).base64EncodedString())
        Address = 10.8.0.2/32
        [Peer]
        PublicKey = \(Data(repeating: 4, count: 32).base64EncodedString())
        PresharedKey = \(Data(repeating: 5, count: 32).base64EncodedString())
        Endpoint = vpn.example.net:51820
        AllowedIPs = 10.8.0.0/24
        """

    private func configuration() throws -> WireGuardConfiguration {
        try WireGuardConfigParser.parse(Self.configText).configuration
    }

    private func testKeychain() -> WireGuardProfileKeychain {
        WireGuardProfileKeychain(
            service: "dev.chenda.Oppi.tests.wireguard.\(UUID().uuidString)",
            accessGroup: SharedConstants.keychainAccessGroup
        )
    }

    private func removeAll(_ keychain: WireGuardProfileKeychain) {
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychain.service,
            kSecAttrAccessGroup as String: keychain.accessGroup,
        ] as CFDictionary)
    }

    // MARK: - Keychain

    @Test func aProfileRoundTripsUpdatesInPlaceAndDeletes() throws {
        let keychain = testKeychain()
        defer { removeAll(keychain) }
        var profile = WireGuardProfile(id: UUID().uuidString, name: "Home", configuration: try configuration())

        #expect(try keychain.record(id: profile.id) == nil)
        try keychain.save(profile)
        #expect(try keychain.record(id: profile.id) == profile)

        profile.name = "Cabin"
        try keychain.save(profile)
        #expect(try keychain.record(id: profile.id)?.name == "Cabin")

        // One item for the profile, readable only while unlocked, on this device.
        var result: AnyObject?
        let status = SecItemCopyMatching([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychain.service,
            kSecAttrAccessGroup as String: keychain.accessGroup,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ] as CFDictionary, &result)
        #expect(status == errSecSuccess)
        let items = try #require(result as? [[String: Any]])
        #expect(items.count == 1)
        #expect(items.first?[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)

        let missing = UUID().uuidString
        let read = try keychain.read(ids: [missing, profile.id])
        #expect(read.records.map(\.id) == [profile.id])
        #expect(read.unreadableIds.isEmpty)

        try keychain.delete(id: profile.id)
        #expect(try keychain.record(id: profile.id) == nil)
        // Deleting what is already gone is not an error.
        try keychain.delete(id: profile.id)
    }

    @Test func theStoreKeepsSecretsOnlyInTheKeychain() throws {
        let keychain = testKeychain()
        defer { removeAll(keychain) }
        let suite = "dev.chenda.Oppi.tests.wireguard.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = WireGuardProfileStorage.keychain(keychain, defaults: defaults)

        let store = WireGuardProfileStore(storage: storage)
        store.load()
        #expect(store.loadState == .loaded)
        #expect(store.profiles.isEmpty)
        let added = try store.add(name: "Home", configuration: try configuration())

        let reloaded = WireGuardProfileStore(storage: storage)
        reloaded.load()
        #expect(reloaded.profiles == [added])

        // The defaults hold the ids and nothing of the keys.
        let saved = String(describing: defaults.persistentDomain(forName: suite) ?? [:])
        #expect(saved.contains(added.id))
        for secret in [added.configuration.privateKey, try #require(added.configuration.peers.first?.presharedKey)] {
            #expect(!saved.contains(secret.base64))
        }

        try reloaded.delete(id: added.id, unbinding: ServerStore(loadServers: { .init(records: [], unreadableIds: []) }, saveServer: { _, _ in }).loaded())
        #expect(try keychain.record(id: added.id) == nil)
        let afterDelete = WireGuardProfileStore(storage: storage)
        afterDelete.load()
        #expect(afterDelete.profiles.isEmpty)
    }

    /// Items no list names (a reinstall's leftovers, a record that stopped
    /// decoding) are deleted by the next load; listed ones, even unreadable, stay.
    @Test func aLoadDeletesProfilesTheListDoesNotName() throws {
        let keychain = testKeychain()
        defer { removeAll(keychain) }
        let suite = "dev.chenda.Oppi.tests.wireguard.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let listed = WireGuardProfile(id: UUID().uuidString, name: "Home", configuration: try configuration())
        let stale = WireGuardProfile(id: UUID().uuidString, name: "Old", configuration: try configuration())
        try keychain.save(listed)
        try keychain.save(stale)
        defaults.set([listed.id], forKey: "wireGuardProfileIds")

        let store = WireGuardProfileStore(storage: .keychain(keychain, defaults: defaults))
        store.load()

        #expect(store.profiles == [listed])
        #expect(try keychain.record(id: stale.id) == nil)
        #expect(try keychain.record(id: listed.id) == listed)
    }

    @Test func aFailedReadDeletesNothing() throws {
        var deleted = false
        var storage = WireGuardProfileStorage.memory([])
        storage.read = { _ in throw PairedServerKeychain.ReadFailed(status: errSecInteractionNotAllowed) }
        storage.deleteAll = { _ in deleted = true }
        WireGuardProfileStore(storage: storage).load()
        #expect(!deleted)
    }

    // MARK: - Store rules

    @Test func aFailedReadIsUnavailableNeverEmptyAndRefusesWrites() throws {
        var storage = WireGuardProfileStorage.memory([])
        storage.loadIds = { ["kept"] }
        storage.read = { _ in throw PairedServerKeychain.ReadFailed(status: errSecInteractionNotAllowed) }
        let store = WireGuardProfileStore(storage: storage)
        store.load()
        #expect(store.loadState == .unavailable)
        #expect(throws: WireGuardProfileStore.StoreError.notLoaded) {
            try store.add(name: "Home", configuration: try configuration())
        }
    }

    @Test func deletingUnbindsTheServersThatUsedIt() throws {
        let home = WireGuardProfile(id: "home", name: "Home", configuration: try configuration())
        let office = WireGuardProfile(id: "office", name: "Office", configuration: try configuration())
        let store = WireGuardProfileStore(storage: .memory([home, office]))
        store.load()
        // The servers saved, each with the profile it was saved with ("" for none).
        var saved: [String: String] = [:]
        let serverStore = ServerStore(
            loadServers: {
                .init(records: [self.server("a", profile: "home"), self.server("b", profile: "home"), self.server("c", profile: "office")], unreadableIds: [])
            },
            saveServer: { server, _ in saved[server.id] = server.wireGuardProfileId ?? "" }
        ).loaded()

        try store.delete(id: "home", unbinding: serverStore)

        #expect(store.profiles.map(\.id) == ["office"])
        #expect(serverStore.servers.map(\.wireGuardProfileId) == [String?.none, String?.none, "office"])
        #expect(saved == ["sha256:a": "", "sha256:b": ""])
    }

    @Test func aServerThatCannotBeSavedKeepsTheProfile() throws {
        let home = WireGuardProfile(id: "home", name: "Home", configuration: try configuration())
        let store = WireGuardProfileStore(storage: .memory([home]))
        store.load()
        let serverStore = ServerStore(
            loadServers: { .init(records: [self.server("a", profile: "home")], unreadableIds: []) },
            saveServer: { _, _ in throw KeychainError.saveFailed(errSecInteractionNotAllowed) }
        ).loaded()

        #expect(throws: KeychainError.saveFailed(errSecInteractionNotAllowed)) {
            try store.delete(id: "home", unbinding: serverStore)
        }
        #expect(store.profiles == [home])
        #expect(serverStore.servers.first?.wireGuardProfileId == "home")
    }

    @Test func renameSavesTheNewName() throws {
        let store = WireGuardProfileStore(storage: .memory([WireGuardProfile(id: "home", name: "Home", configuration: try configuration())]))
        store.load()
        try store.rename(id: "home", to: "Cabin")
        let reread = store.profile(id: "home")
        #expect(reread?.name == "Cabin")
    }

    @Test func theDefaultNameIsTheFirstPeersHost() throws {
        #expect(WireGuardProfile.defaultName(for: try configuration()) == "vpn.example.net")
        #expect(WireGuardProfile.defaultName(for: nil) == "WireGuard")
    }

    private func server(_ id: String, profile: String?) -> PairedServer {
        guard var server = PairedServer(from: ServerCredentials(
            host: "\(id).example.net", port: 7749, token: "sk_test", name: id, serverFingerprint: "sha256:\(id)"
        )) else { preconditionFailure("fingerprint given") }
        server.wireGuardProfileId = profile
        return server
    }
}

private extension ServerStore {
    func loaded() -> ServerStore {
        load()
        return self
    }
}
