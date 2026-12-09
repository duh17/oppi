import Foundation
import OSLog
import Security

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "WireGuardProfileStore")

/// A WireGuard configuration this device keeps, under the name the person gave
/// it. A paired server uses at most one (`PairedServer.wireGuardProfileId`).
struct WireGuardProfile: Identifiable, Codable, Hashable, Sendable {
    let id: String
    var name: String
    var configuration: WireGuardConfiguration

    /// The name a new profile takes when none is typed: its first peer's host.
    static func defaultName(for configuration: WireGuardConfiguration?) -> String {
        configuration?.peers.first?.endpoint.host ?? String(localized: "WireGuard")
    }
}

/// One Keychain item per profile, holding the whole profile: its keys are
/// secrets, and the rest is small, so the profile reads in one query and never
/// half exists. `WhenUnlockedThisDeviceOnly` in the app group, like a paired
/// server's record; reads take `PairedServerKeychain`'s rule, so a locked
/// device's read fails and never reads as "no profiles".
struct WireGuardProfileKeychain: Sendable {
    /// The app's own items. Tests pass a service of their own.
    static let app = Self(
        service: "\(SharedConstants.keychainService).wireguard",
        accessGroup: SharedConstants.keychainAccessGroup
    )

    let service: String
    let accessGroup: String

    /// Updates the stored item in place, and adds it only when it is absent, so
    /// no reader ever sees the profile missing between a delete and an add.
    func save(_ profile: WireGuardProfile) throws {
        let data = try JSONEncoder().encode(profile)
        let updateStatus = SecItemUpdate(
            query(id: profile.id) as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else { throw KeychainError.saveFailed(updateStatus) }
        var add = query(id: profile.id)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.saveFailed(status) }
    }

    /// The profile stored under `id`, or nil when none is.
    func record(id: String) throws -> WireGuardProfile? {
        var lookup = query(id: id)
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        return try PairedServerKeychain.decode(WireGuardProfile.self, status: status, result: result)
    }

    func read(ids: [String]) throws -> PairedServerKeychain.Read<WireGuardProfile> {
        try PairedServerKeychain.read(ids: ids) { try record(id: $0) }
    }

    /// Removes the profile's item; one that is already gone is not an error.
    func delete(id: String) throws {
        let status = SecItemDelete(query(id: id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.deleteFailed(status) }
    }

    /// Deletes every item of the service that `ids` does not name: items an
    /// earlier install left behind, or records that no longer decoded.
    func deleteAll(except ids: Set<String>) throws {
        var lookup = serviceQuery
        lookup[kSecReturnAttributes as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: AnyObject?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            throw PairedServerKeychain.ReadFailed(status: status)
        }
        for case let account as String in items.lazy.map({ $0[kSecAttrAccount as String] }) where !ids.contains(account) {
            try delete(id: account)
        }
    }

    private var serviceQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccessGroup as String: accessGroup,
        ]
    }

    private func query(id: String) -> [String: Any] {
        var query = serviceQuery
        query[kSecAttrAccount as String] = id
        return query
    }
}

/// Where the store keeps its profiles: the ids in order, and one record per id.
struct WireGuardProfileStorage {
    var loadIds: () -> [String]
    var saveIds: ([String]) -> Void
    var read: ([String]) throws -> PairedServerKeychain.Read<WireGuardProfile>
    var save: (WireGuardProfile) throws -> Void
    var delete: (String) throws -> Void
    /// Deletes every stored profile the ids do not name.
    var deleteAll: (_ except: Set<String>) throws -> Void

    /// The ids in `defaults` (not secret), the profiles in `keychain`. As with
    /// paired servers, the list is the index: a reinstall wipes it, so items a
    /// deleted app left in the Keychain do not come back, and the next load
    /// deletes them.
    static func keychain(
        _ keychain: WireGuardProfileKeychain = .app,
        defaults: UserDefaults = .standard,
        key: String = "wireGuardProfileIds"
    ) -> Self {
        Self(
            loadIds: { defaults.stringArray(forKey: key) ?? [] },
            saveIds: { defaults.set($0, forKey: key) },
            read: { try keychain.read(ids: $0) },
            save: { try keychain.save($0) },
            delete: { try keychain.delete(id: $0) },
            deleteAll: { try keychain.deleteAll(except: $0) }
        )
    }

    #if DEBUG
    /// Profiles in memory only, for screenshot previews and tests.
    static func memory(_ profiles: [WireGuardProfile]) -> Self {
        final class Box {
            var ids: [String]
            var records: [String: WireGuardProfile]

            init(_ profiles: [WireGuardProfile]) {
                ids = profiles.map(\.id)
                records = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
            }
        }
        let box = Box(profiles)
        return Self(
            loadIds: { box.ids },
            saveIds: { box.ids = $0 },
            read: { ids in .init(records: ids.compactMap { box.records[$0] }, unreadableIds: []) },
            save: { box.records[$0.id] = $0 },
            delete: { box.records[$0] = nil },
            deleteAll: { ids in box.records = box.records.filter { ids.contains($0.key) } }
        )
    }
    #endif
}

/// The WireGuard profiles on this device, as Settings › WireGuard lists them.
///
/// Like `ServerStore`, it does not read the Keychain when it is made, and a read
/// that fails marks it `.unavailable` instead of empty; writes refuse until a
/// read succeeded, so a list that was never read cannot replace the stored one.
@MainActor @Observable
final class WireGuardProfileStore {
    enum LoadState: Equatable, Sendable {
        case unloaded
        /// The Keychain could not be read (the device is locked). `profiles` is not the list.
        case unavailable
        case loaded
    }

    enum StoreError: LocalizedError, Equatable {
        case notLoaded

        var errorDescription: String? {
            String(localized: "WireGuard configurations are not loaded")
        }
    }

    private(set) var profiles: [WireGuardProfile] = []
    private(set) var loadState: LoadState = .unloaded
    /// Listed profiles whose record could not be read: still kept, so a
    /// transient failure cannot drop them from the list.
    @ObservationIgnored private var unreadableIds: [String] = []
    @ObservationIgnored private let storage: WireGuardProfileStorage

    init(storage: WireGuardProfileStorage = .keychain()) {
        self.storage = storage
    }

    /// Reads the list. A failure keeps what was there and marks the store
    /// `.unavailable`.
    ///
    /// A read that succeeded then deletes the stored profiles the list does
    /// not name, so no private key outlives its listing. Only this store
    /// writes them, on the main actor, so the sweep cannot race a save.
    func load() {
        let ids: [String]
        do {
            ids = storage.loadIds()
            let read = try storage.read(ids)
            profiles = read.records
            unreadableIds = read.unreadableIds
            loadState = .loaded
        } catch {
            loadState = .unavailable
            logger.error("WireGuard profiles unavailable: \(error.localizedDescription, privacy: .public)")
            return
        }
        do {
            try storage.deleteAll(Set(ids))
        } catch {
            logger.error("Stale WireGuard profiles not deleted: \(error.localizedDescription, privacy: .public)")
        }
    }

    func profile(id: String) -> WireGuardProfile? {
        profiles.first { $0.id == id }
    }

    /// Saves a new profile and lists it last.
    @discardableResult
    func add(name: String, configuration: WireGuardConfiguration) throws -> WireGuardProfile {
        try requireLoaded()
        let profile = WireGuardProfile(id: UUID().uuidString, name: name, configuration: configuration)
        try storage.save(profile)
        profiles.append(profile)
        saveIds()
        return profile
    }

    func rename(id: String, to name: String) throws {
        try requireLoaded()
        guard let index = profiles.firstIndex(where: { $0.id == id }), profiles[index].name != name else { return }
        var renamed = profiles[index]
        renamed.name = name
        try storage.save(renamed)
        profiles[index] = renamed
    }

    /// Deletes the profile, after the servers that use it stop using it: no
    /// server is ever left bound to a profile that is gone. A server that
    /// cannot be saved stops the delete, and the profile stays.
    func delete(id: String, unbinding serverStore: ServerStore) throws {
        try requireLoaded()
        // A server whose record did not load keeps its id; a missing profile means do not connect (fail closed).
        for server in serverStore.servers where server.wireGuardProfileId == id {
            try serverStore.setWireGuardProfile(id: server.id, to: nil)
        }
        try storage.delete(id)
        profiles.removeAll { $0.id == id }
        unreadableIds.removeAll { $0 == id }
        saveIds()
    }

    private func requireLoaded() throws {
        guard loadState == .loaded else { throw StoreError.notLoaded }
    }

    private func saveIds() {
        storage.saveIds(profiles.map(\.id) + unreadableIds)
    }
}
