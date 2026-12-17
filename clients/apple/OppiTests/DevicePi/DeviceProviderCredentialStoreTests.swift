import Foundation
import Security
import PiDeviceKit
import Testing
@testable import Oppi

@Suite("DeviceProviderCredentialStore", .serialized)
struct DeviceProviderCredentialStoreTests {
    private static let fakeKey = "sk-ant-test-0000"
    private static let replacementFakeKey = "sk-ant-test-9999"
    private static let fakeOpenAIKey = "sk-openai-test-0000"
    private static let fakeOAuthAccess = "oauth-access-test-0000"
    private static let fakeOAuthRefresh = "oauth-refresh-test-0000"

    private func makeStore() -> KeychainDeviceProviderCredentialStore {
        KeychainDeviceProviderCredentialStore(
            service: "dev.chenda.Oppi.tests.device-credentials.\(UUID().uuidString)"
        )
    }

    private func cleanup(_ store: KeychainDeviceProviderCredentialStore) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: store.service,
            kSecAttrSynchronizable as String: false,
        ]
        SecItemDelete(query as CFDictionary)
    }

    private func rawKeychainItems(for store: KeychainDeviceProviderCredentialStore) throws -> [[String: Any]] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: store.service,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return []
        }
        #expect(status == errSecSuccess)
        return try #require(result as? [[String: Any]])
    }

    @Test func saveReadReplaceAndDeleteRoundTrip() throws {
        let store = makeStore()
        defer { cleanup(store) }

        #expect(try store.read(for: "anthropic") == nil)
        #expect(try store.list().isEmpty)

        try store.save(.apiKey(Self.fakeKey), for: "anthropic")
        #expect(try store.read(for: "anthropic") == .apiKey(Self.fakeKey))

        // Replace in place: still one Keychain item, with the updated value.
        try store.save(.apiKey(Self.replacementFakeKey), for: "anthropic")
        #expect(try store.read(for: "anthropic") == .apiKey(Self.replacementFakeKey))
        #expect(try rawKeychainItems(for: store).count == 1)

        try store.delete(for: "anthropic")
        #expect(try store.read(for: "anthropic") == nil)
        #expect(try store.list().isEmpty)

        // Deleting an absent provider is idempotent.
        try store.delete(for: "anthropic")
    }

    @Test func oauthCredentialFitsWithoutMigrationAndMatchesPiAIShape() throws {
        let store = makeStore()
        defer { cleanup(store) }

        let expires: Int64 = 1_800_000_000_000
        let oauth = DeviceProviderCredential.OAuth(
            access: Self.fakeOAuthAccess,
            refresh: Self.fakeOAuthRefresh,
            expires: expires
        )

        // Start with an API key, then replace with OAuth in the same item slot.
        try store.save(.apiKey(Self.fakeKey), for: "anthropic")
        try store.save(.oauth(oauth), for: "anthropic")

        #expect(try store.read(for: "anthropic") == .oauth(oauth))
        #expect(try store.list() == [
            DeviceProviderCredentialMetadata(
                providerId: "anthropic",
                kind: .oauth,
                expiresAt: expires
            ),
        ])

        // Wire JSON matches pi-ai's Credential shape directly.
        let apiKeyJSON = try JSONEncoder().encode(DeviceProviderCredential.apiKey(Self.fakeKey))
        let apiKeyObject = try #require(
            try JSONSerialization.jsonObject(with: apiKeyJSON) as? [String: Any]
        )
        #expect(apiKeyObject["type"] as? String == "api_key")
        #expect(apiKeyObject["key"] as? String == Self.fakeKey)

        let oauthJSON = try JSONEncoder().encode(DeviceProviderCredential.oauth(oauth))
        let oauthObject = try #require(
            try JSONSerialization.jsonObject(with: oauthJSON) as? [String: Any]
        )
        #expect(oauthObject["type"] as? String == "oauth")
        #expect(oauthObject["access"] as? String == Self.fakeOAuthAccess)
        #expect(oauthObject["refresh"] as? String == Self.fakeOAuthRefresh)
        #expect((oauthObject["expires"] as? NSNumber)?.int64Value == expires)
    }

    @Test func keychainAttributesAreAfterFirstUnlockThisDeviceOnlyNotSynchronizableAndAppPrivate() throws {
        let store = makeStore()
        defer { cleanup(store) }

        try store.save(.apiKey(Self.fakeKey), for: "anthropic")

        func assertAttributes() throws {
            let items = try rawKeychainItems(for: store)
            #expect(items.count == 1)
            let item = try #require(items.first)
            #expect(
                item[kSecAttrAccessible as String] as? String
                    == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
            )
            let syncValue = (item[kSecAttrSynchronizable as String] as? NSNumber)?.boolValue ?? false
            #expect(!syncValue)
            let accessGroup = item[kSecAttrAccessGroup as String] as? String
            #expect(accessGroup != SharedConstants.keychainAccessGroup)
            if let generic = item[kSecAttrGeneric as String] as? Data {
                let genericText = String(decoding: generic, as: UTF8.self)
                #expect(!genericText.contains(Self.fakeKey))
                #expect(!genericText.contains(Self.replacementFakeKey))
            }
        }

        try assertAttributes()

        // Updating in place preserves accessibility, non-synchronizable, and app-private scope.
        try store.save(.apiKey(Self.replacementFakeKey), for: "anthropic")
        try assertAttributes()
    }

    @Test func listReturnsMetadataOnlyAndNeverReturnsSecrets() throws {
        let store = makeStore()
        defer { cleanup(store) }

        try store.save(.apiKey(Self.fakeOpenAIKey), for: "openai")
        try store.save(.apiKey(Self.fakeKey), for: "anthropic")

        let list = try store.list()
        #expect(list == [
            DeviceProviderCredentialMetadata(providerId: "anthropic", kind: .apiKey, expiresAt: nil),
            DeviceProviderCredentialMetadata(providerId: "openai", kind: .apiKey, expiresAt: nil),
        ])

        let described = String(describing: list)
        let reflected = String(reflecting: list)
        var dumped = ""
        dump(list, to: &dumped)

        for rendered in [described, reflected, dumped] {
            #expect(!rendered.contains(Self.fakeKey))
            #expect(!rendered.contains(Self.fakeOpenAIKey))
            #expect(!rendered.contains("0000"))
        }
    }

    @Test func oauthCredentialKeepsTheSignInsOtherFieldsThroughTheKeychain() async throws {
        let store = makeStore()
        defer { cleanup(store) }

        let written: [String: Any] = [
            "type": "oauth",
            "access": "access-0000",
            "refresh": "refresh-0000",
            "expires": 1_900_000_000_000,
            "clientId": "app_issued_client",
            "scopes": ["openid", "chatgpt.tokens.use.direct"],
            "accountId": "acct-1",
        ]
        try await store.writeCredential(try JSONSerialization.data(withJSONObject: written), providerId: "openai")

        let read = try #require(try await store.readCredential(providerId: "openai"))
        let object = try #require(try JSONSerialization.jsonObject(with: read) as? [String: Any])
        #expect(object["clientId"] as? String == "app_issued_client")
        #expect(object["scopes"] as? [String] == ["openid", "chatgpt.tokens.use.direct"])
        #expect(object["accountId"] as? String == "acct-1")
        #expect(object["expires"] as? Int64 == 1_900_000_000_000)
        #expect(try await store.listCredentials() == [PiCredentialInfo(providerId: "openai", type: "oauth")])
        #expect(try store.list() == [
            DeviceProviderCredentialMetadata(providerId: "openai", kind: .oauth, expiresAt: 1_900_000_000_000),
        ])
    }

    @Test func refreshedTokenWithFractionalExpiryStillSaves() async throws {
        let store = makeStore()
        defer { cleanup(store) }

        let written: [String: Any] = ["type": "oauth", "access": "a", "refresh": "r", "expires": 1_900_000_000_000.6]
        try await store.writeCredential(try JSONSerialization.data(withJSONObject: written), providerId: "openai")

        #expect(try store.list() == [
            DeviceProviderCredentialMetadata(providerId: "openai", kind: .oauth, expiresAt: 1_900_000_000_001),
        ])
    }

    @Test func listReturnsUnknownKindForUndecodableMetadataWhileReadStaysFailClosed() throws {
        let store = makeStore()
        defer { cleanup(store) }

        try store.save(.apiKey(Self.fakeKey), for: "anthropic")
        let brokenQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: store.service,
            kSecAttrAccount as String: "broken",
            kSecAttrSynchronizable as String: false,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrGeneric as String: Data("not-metadata".utf8),
            kSecValueData as String: Data("not-a-credential".utf8),
        ]
        #expect(SecItemAdd(brokenQuery as CFDictionary, nil) == errSecSuccess)

        #expect(try store.list() == [
            DeviceProviderCredentialMetadata(providerId: "anthropic", kind: .apiKey, expiresAt: nil),
            DeviceProviderCredentialMetadata(providerId: "broken", kind: .unknown, expiresAt: nil),
        ])
        #expect(throws: DeviceCredentialStoreError.corruptCredential(providerId: "broken")) {
            try store.read(for: "broken")
        }

        try store.delete(for: "broken")
        #expect(try store.list() == [
            DeviceProviderCredentialMetadata(providerId: "anthropic", kind: .apiKey, expiresAt: nil),
        ])
    }

    @Test func validationAndRedactedDescriptionsNeverLeakSecrets() {
        let store = makeStore()

        #expect(throws: DeviceCredentialStoreError.invalidProviderId) {
            try store.save(.apiKey(Self.fakeKey), for: "   ")
        }
        #expect(throws: DeviceCredentialStoreError.emptyCredential(providerId: "anthropic")) {
            try store.save(.apiKey("   "), for: "anthropic")
        }
        #expect(throws: DeviceCredentialStoreError.emptyCredential(providerId: "anthropic")) {
            try store.save(
                .oauth(.init(access: "", refresh: Self.fakeOAuthRefresh, expires: 1)),
                for: "anthropic"
            )
        }

        let apiKeyCred = DeviceProviderCredential.apiKey(Self.fakeKey)
        #expect(!String(describing: apiKeyCred).contains(Self.fakeKey))
        #expect(!String(reflecting: apiKeyCred).contains(Self.fakeKey))
        var apiKeyDump = ""
        dump(apiKeyCred, to: &apiKeyDump)
        #expect(!apiKeyDump.contains(Self.fakeKey))

        let oauth = DeviceProviderCredential.OAuth(
            access: Self.fakeOAuthAccess,
            refresh: Self.fakeOAuthRefresh,
            expires: 123
        )
        let oauthCred = DeviceProviderCredential.oauth(oauth)
        #expect(!String(describing: oauthCred).contains(Self.fakeOAuthAccess))
        #expect(!String(describing: oauthCred).contains(Self.fakeOAuthRefresh))
        #expect(!String(reflecting: oauthCred).contains(Self.fakeOAuthAccess))
        #expect(!String(reflecting: oauthCred).contains(Self.fakeOAuthRefresh))
        var oauthDump = ""
        dump(oauthCred, to: &oauthDump)
        #expect(!oauthDump.contains(Self.fakeOAuthAccess))
        #expect(!oauthDump.contains(Self.fakeOAuthRefresh))
        var oauthValueDump = ""
        dump(oauth, to: &oauthValueDump)
        #expect(!oauthValueDump.contains(Self.fakeOAuthAccess))
        #expect(!oauthValueDump.contains(Self.fakeOAuthRefresh))

        let saveError = DeviceCredentialStoreError.saveFailed(providerId: "anthropic", status: errSecInteractionNotAllowed)
        let message = saveError.localizedDescription
        #expect(message.contains("anthropic"))
        #expect(message.contains("\(errSecInteractionNotAllowed)"))
        #expect(!message.contains(Self.fakeKey))
    }
}
