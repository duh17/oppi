import CryptoKit
import Foundation
import os
import Security

/// Push state the app writes and the Notification Service Extension reads, while the phone
/// may be locked (spec §1, §2.5, §2.6):
///
/// - push keys in the shared keychain group, `AfterFirstUnlockThisDeviceOnly`;
/// - the redaction snapshot, the replay ledger, and the sessions behind the app icon badge as
///   App Group files with `completeUntilFirstUserAuthentication` protection.
///
/// Read failures fail closed: no key means the fallback text and an unreadable snapshot
/// means everything is redacted. An unreadable replay ledger is reset instead, so one bad
/// file cannot turn every later push into the fallback; a ledger that cannot be saved
/// rejects the push.
enum PushSharedStore {
    /// Same subsystem and category as the app's push logging. Never log plaintext or keys.
    static let logger = Logger(subsystem: "dev.chenda.Oppi", category: "Push")

    // MARK: - Push keys

    /// One push key, X25519 or X-Wing. Both kinds share the keychain service, access class, and
    /// group, and each is stored under its own `kid`.
    struct KeyRecord: Codable, Equatable, Sendable {
        /// 32 bytes: the raw X25519 private key, or the X-Wing seed.
        let privateKey: Data
        let kem: PushEnvelope.KEM
        let serverId: String
        /// Raw Ed25519 identity key of that server, checked against its pinned fingerprint.
        let serverPublicKey: Data
        let createdAt: Date

        init(privateKey: Data, kem: PushEnvelope.KEM, serverId: String, serverPublicKey: Data, createdAt: Date) {
            self.privateKey = privateKey
            self.kem = kem
            self.serverId = serverId
            self.serverPublicKey = serverPublicKey
            self.createdAt = createdAt
        }

        var publicKey: Data {
            get throws { try kem.publicKey(forPrivateKey: privateKey) }
        }

        var keyId: Data {
            get throws { PushEnvelope.keyId(forPublicKey: try publicKey) }
        }

        var material: PushKeyMaterial {
            PushKeyMaterial(privateKey: privateKey, kem: kem, serverPublicKey: serverPublicKey, serverId: serverId)
        }

        // An X-Wing seed is stored as `xwingSeed`, never `privateKey`: a build from before
        // X-Wing decodes `privateKey` alone, so it skips these records instead of taking a seed
        // for an X25519 key. A record with `privateKey` is X25519, as every older one is.
        private enum CodingKeys: String, CodingKey {
            case privateKey, xwingSeed, serverId, serverPublicKey, createdAt
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if let seed = try c.decodeIfPresent(Data.self, forKey: .xwingSeed) {
                privateKey = seed
                kem = .xwing
            } else {
                privateKey = try c.decode(Data.self, forKey: .privateKey)
                kem = .x25519
            }
            serverId = try c.decode(String.self, forKey: .serverId)
            serverPublicKey = try c.decode(Data.self, forKey: .serverPublicKey)
            createdAt = try c.decode(Date.self, forKey: .createdAt)
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(privateKey, forKey: kem == .xwing ? .xwingSeed : .privateKey)
            try c.encode(serverId, forKey: .serverId)
            try c.encode(serverPublicKey, forKey: .serverPublicKey)
            try c.encode(createdAt, forKey: .createdAt)
        }
    }

    static let keyService = "\(SharedConstants.keychainService).push-key"

    private static func keyQuery(account: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keyService,
            kSecAttrAccessGroup as String: SharedConstants.keychainAccessGroup,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }

    static func loadKey(keyId: Data) -> KeyRecord? {
        var query = keyQuery(account: keyId.base64URLEncodedString)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(KeyRecord.self, from: data)
    }

    static func saveKey(_ record: KeyRecord) throws {
        let account = try record.keyId.base64URLEncodedString
        let data = try JSONEncoder().encode(record)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            // Pushes arrive while the phone is locked; the key never leaves this device.
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let update = SecItemUpdate(keyQuery(account: account) as CFDictionary, attributes as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw PushStoreError.keychain(update) }
        let add = keyQuery(account: account).merging(attributes) { _, new in new }
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw PushStoreError.keychain(status) }
    }

    /// Every stored push key, newest first.
    static func allKeys() -> [KeyRecord] {
        var query = keyQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [Data] else { return [] }
        return items
            .compactMap { try? JSONDecoder().decode(KeyRecord.self, from: $0) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    static func deleteKey(keyId: Data) {
        SecItemDelete(keyQuery(account: keyId.base64URLEncodedString) as CFDictionary)
    }

    // MARK: - App Group files

    /// The App Group directory of every push file and lock. The app's stronger at-rest class
    /// must never reach it (`LocalDataProtection`): the extension opens these files while the
    /// phone is locked.
    static let stateDirectoryName = "push-state"

    private static func stateDirectory() throws -> URL {
        let container = try CrossProcessFileLock.appGroupContainer(identifier: SharedConstants.appGroupIdentifier)
        let directory = container.appendingPathComponent(stateDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [
                .posixPermissions: 0o700,
                .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication,
            ]
        )
        // Builds before `LocalDataProtection` skipped this directory could have made it
        // stronger, and a file created in it takes its class. Nil where the file system has
        // no data protection.
        if let current = try? directory.resourceValues(forKeys: [.fileProtectionKey]).fileProtection,
           current != .completeUntilFirstUserAuthentication {
            try? (directory as NSURL).setResourceValue(
                URLFileProtection.completeUntilFirstUserAuthentication,
                forKey: .fileProtectionKey
            )
        }
        return directory
    }

    private static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Run `body` holding the cross-process lock `name` in `directory`. The lock file has the
    /// same class as the files it guards, so the extension can take it while the phone is
    /// locked. Nil, logged with the errno, when the lock cannot be taken.
    private static func withLock<T>(_ name: String, in directory: URL, _ body: () -> T) -> T? {
        do {
            return try CrossProcessFileLock.withLock(
                fileAt: directory.appendingPathComponent("\(name).lock"),
                protection: .completeUntilFirstUserAuthentication,
                body
            )
        } catch {
            let nsError = error as NSError
            logger.error(
                "Push \(name, privacy: .public) lock failed (\(nsError.domain, privacy: .public) \(nsError.code, privacy: .public))"
            )
            return nil
        }
    }

    // MARK: Redaction snapshot

    static func saveRedactionSnapshot(_ snapshot: PushRedactionSnapshot) throws {
        let url = try stateDirectory().appendingPathComponent("redaction.json")
        try write(JSONEncoder().encode(snapshot), to: url)
    }

    /// `.unknown` (redact everything) when missing or unreadable.
    static func loadRedactionSnapshot() -> PushRedactionSnapshot {
        guard let url = try? stateDirectory().appendingPathComponent("redaction.json"),
              let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(PushRedactionSnapshot.self, from: data) else {
            return .unknown
        }
        return snapshot
    }

    // MARK: Replay ledger

    /// Record a push's message id for `keyId` (spec §2.5 step 7). False for a replay, or when
    /// the ledger cannot be locked or saved.
    static func acceptMessage(_ messageId: Data, keyId: Data, now: Date) -> Bool {
        guard let directory = try? stateDirectory() else {
            logger.error("Push replay ledger unavailable; showing the fallback")
            return false
        }
        let accepted = withLock("replay", in: directory) {
            acceptMessage(
                messageId,
                keyId: keyId,
                now: now,
                ledgerURL: directory.appendingPathComponent("replay.json"),
                liveKeyIds: { Set(allKeys().compactMap { try? $0.keyId.base64URLEncodedString }) }
            )
        }
        return accepted ?? false
    }

    /// The ledger read-modify-write; the caller holds the cross-process lock.
    static func acceptMessage(
        _ messageId: Data,
        keyId: Data,
        now: Date,
        ledgerURL url: URL,
        liveKeyIds: () -> Set<String>
    ) -> Bool {
        var ledger = PushReplayLedger()
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                ledger = try JSONDecoder().decode(PushReplayLedger.self, from: Data(contentsOf: url))
            } catch {
                // Resetting forgets ids accepted within the last window, so a replay of one of
                // them could show once more. Keeping the bad file would show the fallback for
                // every push from now on.
                let nsError = error as NSError
                logger.error(
                    "Push replay ledger unreadable (\(nsError.domain, privacy: .public) \(nsError.code, privacy: .public)); resetting it"
                )
            }
        }
        guard ledger.accept(messageId: messageId, keyId: keyId, now: now) else { return false }
        // Entries for deleted keys go with them.
        ledger.retainKeys(liveKeyIds().union([keyId.base64URLEncodedString]))
        do {
            try write(JSONEncoder().encode(ledger), to: url)
            return true
        } catch {
            let nsError = error as NSError
            logger.error(
                "Push replay ledger not saved (\(nsError.domain, privacy: .public) \(nsError.code, privacy: .public)); showing the fallback"
            )
            return false
        }
    }

    // MARK: Session badge

    /// Apply `change` to the stored sessions waiting on the user (`SessionBadge`) under the
    /// cross-process lock the app and the extension share. Nil when the set cannot be
    /// locked or saved.
    static func updateSessionBadge(_ change: (inout SessionBadge) -> Void) -> SessionBadge? {
        guard let directory = try? stateDirectory() else {
            logger.error("Session badge unavailable")
            return nil
        }
        let updated = withLock("badge", in: directory) {
            updateSessionBadge(at: directory.appendingPathComponent("badge.json"), change)
        }
        return updated.flatMap { $0 }
    }

    /// The badge read-modify-write; the caller holds the cross-process lock. A missing or
    /// unreadable file starts empty.
    static func updateSessionBadge(at url: URL, _ change: (inout SessionBadge) -> Void) -> SessionBadge? {
        let stored = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(SessionBadge.self, from: $0) }
        var badge = stored ?? SessionBadge()
        change(&badge)
        guard badge != stored else { return badge }
        do {
            try write(JSONEncoder().encode(badge), to: url)
            return badge
        } catch {
            let nsError = error as NSError
            logger.error(
                "Session badge not saved (\(nsError.domain, privacy: .public) \(nsError.code, privacy: .public))"
            )
            return nil
        }
    }
}

enum PushStoreError: Error, Equatable {
    case keychain(OSStatus)
}
