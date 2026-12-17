import Foundation
import Testing
@testable import Oppi

@Suite("Pairing push plaintext")
struct PushPairingPlaintextTests {
    private let serverId = "sha256:server"

    @Test func decodesPairingApprovalAndOmitsSessionId() throws {
        let plaintext = try decode("""
        {
          "v": 1,
          "ts": 1760000000000,
          "event": "pairing_approval",
          "approvalId": "pa_1",
          "title": "Approve New Device?",
          "body": "iPad wants to pair (invite, 100.64.0.7)."
        }
        """)
        #expect(plaintext.event == .pairingApproval)
        #expect(plaintext.approvalId == "pa_1")
        #expect(plaintext.sessionId == nil)
        #expect(plaintext.deviceId == nil)
    }

    @Test func decodesDeviceEnrolled() throws {
        let plaintext = try decode("""
        {
          "v": 1,
          "ts": 1760000000000,
          "event": "device_enrolled",
          "deviceId": "dev_new",
          "title": "New Device Paired",
          "body": "iPad paired (invite, 100.64.0.7)."
        }
        """)
        #expect(plaintext.event == .deviceEnrolled)
        #expect(plaintext.deviceId == "dev_new")
        #expect(plaintext.sessionId == nil)
    }

    @Test func decodesPluginDisabledAndOmitsSessionId() throws {
        let plaintext = try decode("""
        {
          "v": 1,
          "ts": 1760000000000,
          "event": "plugin_disabled",
          "plugin": "flaky-plugin",
          "title": "Plugin Disabled",
          "body": "flaky-plugin crashed the server: boom — turned off. Fix it, then run oppi extensions enable flaky-plugin."
        }
        """)
        #expect(plaintext.event == .pluginDisabled)
        #expect(plaintext.plugin == "flaky-plugin")
        #expect(plaintext.sessionId == nil)
        #expect(plaintext.approvalId == nil)
        #expect(plaintext.deviceId == nil)
    }

    @Test func decodesVaultChangedAndOmitsSessionId() throws {
        let plaintext = try decode("""
        {
          "v": 1,
          "ts": 1760000000000,
          "event": "vault_changed",
          "providerId": "anthropic",
          "title": "Credential Vault",
          "body": "anthropic: approval waiting."
        }
        """)
        #expect(plaintext.event == .vaultChanged)
        #expect(plaintext.providerId == "anthropic")
        #expect(plaintext.sessionId == nil)
        #expect(plaintext.approvalId == nil)
        #expect(plaintext.deviceId == nil)
        #expect(plaintext.plugin == nil)
    }

    @Test func decodesVaultChangedIgnoringUnknownFields() throws {
        let plaintext = try decode("""
        {
          "v": 1,
          "ts": 1760000000000,
          "event": "vault_changed",
          "providerId": "openai",
          "title": "Credential Vault",
          "body": "openai: credential stored.",
          "futureField": "ignored",
          "futureCount": 3
        }
        """)
        #expect(plaintext.event == .vaultChanged)
        #expect(plaintext.providerId == "openai")
        #expect(plaintext.title == "Credential Vault")
        #expect(plaintext.body == "openai: credential stored.")
    }

    @Test func unknownEventIsRejectedAsPlaintext() throws {
        let json = #"{"v":1,"ts":1,"event":"future_vault_event","providerId":"anthropic","title":"Credential Vault","body":"Changed."}"#
        #expect(throws: DecodingError.self) {
            try decode(json)
        }
        #expect(throws: PushEnvelopeRejection.plaintext) {
            try PushEnvelopeOpener.decodePadded(padded(json))
        }
    }

    @Test func sessionEventWithoutSessionIdIsRejectedAsPlaintext() throws {
        let json = #"{"v":1,"ts":1,"event":"notify","title":"Report ready","body":"Read it."}"#
        #expect(throws: DecodingError.self) {
            try decode(json)
        }
        #expect(throws: PushEnvelopeRejection.plaintext) {
            try PushEnvelopeOpener.decodePadded(padded(json))
        }
    }

    @Test func pairingApprovalWithoutApprovalIdIsRejectedAsPlaintext() throws {
        let json = #"{"v":1,"ts":1,"event":"pairing_approval","title":"Approve New Device?","body":"Waiting."}"#
        #expect(throws: DecodingError.self) {
            try decode(json)
        }
        #expect(throws: PushEnvelopeRejection.plaintext) {
            try PushEnvelopeOpener.decodePadded(padded(json))
        }
    }

    @Test func pluginDisabledWithoutPluginIsRejectedAsPlaintext() throws {
        let json = #"{"v":1,"ts":1,"event":"plugin_disabled","title":"Plugin Disabled","body":"Crashed."}"#
        #expect(throws: DecodingError.self) {
            try decode(json)
        }
        #expect(throws: PushEnvelopeRejection.plaintext) {
            try PushEnvelopeOpener.decodePadded(padded(json))
        }
    }

    @Test func vaultChangedWithoutProviderIdIsRejectedAsPlaintext() throws {
        let json = #"{"v":1,"ts":1,"event":"vault_changed","title":"Credential Vault","body":"Changed."}"#
        #expect(throws: DecodingError.self) {
            try decode(json)
        }
        #expect(throws: PushEnvelopeRejection.plaintext) {
            try PushEnvelopeOpener.decodePadded(padded(json))
        }
    }

    @Test func pairingApprovalPresentsTimeSensitiveSoundAndUserInfo() throws {
        let plaintext = PushPlaintext(
            v: 1,
            ts: 1,
            event: .pairingApproval,
            title: "Approve New Device?",
            body: "iPad wants to pair (invite, 100.64.0.7).",
            approvalId: "pa_1"
        )
        let alert = PushAlertPresentation.make(serverId: serverId, plaintext: plaintext, redacted: false, actionTag: nil)
        #expect(alert.categoryIdentifier == SessionNotificationCategory.pairingApproval)
        #expect(alert.interruption == .timeSensitive)
        #expect(alert.playsSound)
        #expect(alert.threadIdentifier == "pairing:pa_1")
        #expect(alert.userInfo == [
            "event": "pairing_approval",
            "serverId": serverId,
            "approvalId": "pa_1",
        ])
        #expect(!alert.userInfo.keys.contains("sessionId"))
    }

    @Test func deviceEnrolledPresentsActiveWithoutSound() throws {
        let plaintext = PushPlaintext(
            v: 1,
            ts: 1,
            event: .deviceEnrolled,
            title: "New Device Paired",
            body: "iPad paired (invite, 100.64.0.7).",
            deviceId: "dev_new"
        )
        let alert = PushAlertPresentation.make(serverId: serverId, plaintext: plaintext, redacted: false, actionTag: nil)
        #expect(alert.categoryIdentifier == SessionNotificationCategory.deviceEnrolled)
        #expect(alert.interruption == .active)
        #expect(!alert.playsSound)
        #expect(alert.threadIdentifier == "device:dev_new")
        #expect(alert.userInfo == [
            "event": "device_enrolled",
            "serverId": serverId,
            "deviceId": "dev_new",
        ])
    }

    @Test func pluginDisabledPresentsActiveSoundAndUserInfo() throws {
        let plaintext = PushPlaintext(
            v: 1,
            ts: 1,
            event: .pluginDisabled,
            title: "Plugin Disabled",
            body: "flaky-plugin crashed the server: boom — turned off. Fix it, then run oppi extensions enable flaky-plugin.",
            plugin: "flaky-plugin"
        )
        let alert = PushAlertPresentation.make(serverId: serverId, plaintext: plaintext, redacted: false, actionTag: nil)
        #expect(alert.title == "Plugin Disabled")
        #expect(alert.body == plaintext.body)
        #expect(alert.categoryIdentifier == SessionNotificationCategory.pluginDisabled)
        #expect(alert.interruption == .active)
        #expect(alert.playsSound)
        #expect(alert.threadIdentifier == "plugin_disabled:flaky-plugin")
        #expect(alert.targetContentIdentifier == "flaky-plugin")
        #expect(alert.userInfo == [
            "event": "plugin_disabled",
            "serverId": serverId,
            "plugin": "flaky-plugin",
        ])
        #expect(!alert.userInfo.keys.contains("sessionId"))
    }

    @Test func vaultChangedPresentsActiveSoundUserInfoAndNoActionTag() throws {
        let plaintext = PushPlaintext(
            v: 1,
            ts: 1,
            event: .vaultChanged,
            title: "Credential Vault",
            body: "anthropic: approval waiting.",
            providerId: "anthropic"
        )
        let actionTag = PushActionTag(keyId: Data(repeating: 0x01, count: 16), privateKey: Data(repeating: 0x42, count: 32))
        let alert = PushAlertPresentation.make(serverId: serverId, plaintext: plaintext, redacted: false, actionTag: actionTag)
        #expect(alert.title == "Credential Vault")
        #expect(alert.body == "anthropic: approval waiting.")
        #expect(alert.categoryIdentifier == SessionNotificationCategory.vaultChanged)
        #expect(alert.interruption == .active)
        #expect(alert.playsSound)
        #expect(alert.threadIdentifier == "vault_changed:anthropic")
        #expect(alert.targetContentIdentifier == "anthropic")
        #expect(alert.userInfo == [
            "event": "vault_changed",
            "serverId": serverId,
            "providerId": "anthropic",
        ])
        #expect(!alert.userInfo.keys.contains("sessionId"))
        #expect(!alert.userInfo.keys.contains(PushActionTag.tagField))
    }

    @Test func appLockAndServerLockRedactPairingEvents() {
        let plaintext = PushPlaintext(
            v: 1,
            ts: 1,
            event: .pairingApproval,
            title: "Approve New Device?",
            body: "iPad wants to pair (invite, 100.64.0.7).",
            approvalId: "pa_1"
        )
        let appLock = PushRedactionSnapshot(appLockEnabled: true, lockedScopes: [])
        #expect(appLock.redacts(serverId: serverId, plaintext: plaintext))
        let serverLock = PushRedactionSnapshot(
            appLockEnabled: false,
            lockedScopes: [.init(serverId: serverId, workspaceId: nil, sessionId: nil)]
        )
        #expect(serverLock.redacts(serverId: serverId, plaintext: plaintext))

        let redacted = PushAlertPresentation.make(serverId: serverId, plaintext: plaintext, redacted: true, actionTag: nil)
        #expect(redacted.title == String(localized: "Approve New Device?"))
        #expect(redacted.body == String(localized: "A new device is waiting for your approval."))
        #expect(redacted.subtitle.isEmpty)
    }

    @Test func workspaceAndSessionLocksDoNotRedactPairingEvents() {
        let approval = PushPlaintext(
            v: 1,
            ts: 1,
            event: .pairingApproval,
            workspaceId: "w1",
            title: "Approve New Device?",
            body: "iPad wants to pair.",
            approvalId: "pa_1"
        )
        let enrolled = PushPlaintext(
            v: 1,
            ts: 1,
            event: .deviceEnrolled,
            title: "New Device Paired",
            body: "iPad paired.",
            deviceId: "dev_new"
        )
        let snapshot = PushRedactionSnapshot(
            appLockEnabled: false,
            lockedScopes: [
                .init(serverId: serverId, workspaceId: "w1", sessionId: nil),
                .init(serverId: serverId, workspaceId: nil, sessionId: "s1"),
            ]
        )
        #expect(!snapshot.redacts(serverId: serverId, plaintext: approval))
        #expect(!snapshot.redacts(serverId: serverId, plaintext: enrolled))

        let enrolledRedacted = PushAlertPresentation.make(serverId: serverId, plaintext: enrolled, redacted: true, actionTag: nil)
        #expect(enrolledRedacted.title == String(localized: "New Device Paired"))
        #expect(enrolledRedacted.body == String(localized: "A new device was paired with your server."))

        let pluginDisabled = PushPlaintext(
            v: 1,
            ts: 1,
            event: .pluginDisabled,
            title: "Plugin Disabled",
            body: "flaky-plugin crashed the server: boom — turned off.",
            plugin: "flaky-plugin"
        )
        #expect(!snapshot.redacts(serverId: serverId, plaintext: pluginDisabled))
        let appLock = PushRedactionSnapshot(appLockEnabled: true, lockedScopes: [])
        #expect(appLock.redacts(serverId: serverId, plaintext: pluginDisabled))
        let serverLock = PushRedactionSnapshot(
            appLockEnabled: false,
            lockedScopes: [.init(serverId: serverId, workspaceId: nil, sessionId: nil)]
        )
        #expect(serverLock.redacts(serverId: serverId, plaintext: pluginDisabled))

        let pluginRedacted = PushAlertPresentation.make(serverId: serverId, plaintext: pluginDisabled, redacted: true, actionTag: nil)
        #expect(pluginRedacted.title == String(localized: "Plugin Disabled"))
        #expect(pluginRedacted.body == String(localized: "A plugin crashed and was turned off."))
        #expect(pluginRedacted.subtitle.isEmpty)

        let vaultChanged = PushPlaintext(
            v: 1,
            ts: 1,
            event: .vaultChanged,
            title: "Credential Vault",
            body: "anthropic: credential stored.",
            providerId: "anthropic"
        )
        #expect(!snapshot.redacts(serverId: serverId, plaintext: vaultChanged))
        #expect(appLock.redacts(serverId: serverId, plaintext: vaultChanged))
        #expect(serverLock.redacts(serverId: serverId, plaintext: vaultChanged))

        let vaultRedacted = PushAlertPresentation.make(serverId: serverId, plaintext: vaultChanged, redacted: true, actionTag: nil)
        #expect(vaultRedacted.title == String(localized: "Credential Vault"))
        #expect(vaultRedacted.body == String(localized: "A vault credential changed or is waiting for approval."))
        #expect(vaultRedacted.subtitle.isEmpty)
    }

    private func decode(_ json: String) throws -> PushPlaintext {
        try JSONDecoder().decode(PushPlaintext.self, from: Data(json.utf8))
    }

    private func padded(_ json: String) -> Data {
        var data = Data([UInt8(json.utf8.count >> 8), UInt8(json.utf8.count & 0xff)])
        data.append(contentsOf: json.utf8)
        data.append(contentsOf: repeatElement(0, count: PushEnvelope.paddedPlaintextLength - data.count))
        return data
    }
}
