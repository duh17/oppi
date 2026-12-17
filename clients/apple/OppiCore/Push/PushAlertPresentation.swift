import Foundation

/// Locks the Notification Service Extension must honor (spec §2.6). The app writes it to the
/// App Group whenever App Lock or a scoped lock changes; the extension cannot run the app's
/// lock services.
struct PushRedactionSnapshot: Codable, Equatable, Sendable {
    struct Scope: Codable, Hashable, Sendable {
        let serverId: String
        let workspaceId: String?
        let sessionId: String?
    }

    var appLockEnabled: Bool
    /// Every scoped-lock flag: a server, a workspace, or a session.
    var lockedScopes: Set<Scope>

    /// When the snapshot cannot be read, everything is redacted.
    static let unknown = Self(appLockEnabled: true, lockedScopes: [])

    func redacts(serverId: String, plaintext: PushPlaintext) -> Bool {
        // Pairing and server events name no session: workspace and session locks do not apply.
        guard plaintext.event.isSessionEvent else {
            return appLockEnabled
                || lockedScopes.contains(Scope(serverId: serverId, workspaceId: nil, sessionId: nil))
        }
        return redacts(serverId: serverId, workspaceId: plaintext.workspaceId, sessionId: plaintext.sessionId)
    }

    /// For anything that names a session: an alert, or the Live Activity's top line.
    func redacts(serverId: String, workspaceId: String?, sessionId: String?) -> Bool {
        if appLockEnabled { return true }
        if lockedScopes.contains(Scope(serverId: serverId, workspaceId: nil, sessionId: nil)) { return true }
        if let workspaceId,
           lockedScopes.contains(Scope(serverId: serverId, workspaceId: workspaceId, sessionId: nil)) {
            return true
        }
        guard let sessionId else { return false }
        return lockedScopes.contains(Scope(serverId: serverId, workspaceId: nil, sessionId: sessionId))
    }
}

/// The alert a remote push becomes. Built only from a verified, decrypted plaintext, or the
/// fixed fallback.
struct PushAlertPresentation: Equatable, Sendable {
    enum Interruption: Equatable, Sendable {
        case active, timeSensitive
    }

    let title: String
    let subtitle: String
    let body: String
    let categoryIdentifier: String
    let threadIdentifier: String
    let targetContentIdentifier: String?
    /// Tap routing; never anything the lock would hide.
    let userInfo: [String: String]
    let interruption: Interruption
    let playsSound: Bool

    /// Matches the relay's fixed outer alert (relay/src/core/apns.ts `FALLBACK_ALERT`).
    static let fallbackTitle = "Oppi"
    static let fallbackBody = "You have a new notification."
    /// Fallbacks stack together, apart from every session's alerts (spec "Fallback").
    static let fallbackThreadIdentifier = "oppi.push.fallback"

    /// Shown for anything that fails a check: nothing from the push itself.
    static let fallback = Self(
        title: fallbackTitle,
        subtitle: "",
        body: fallbackBody,
        categoryIdentifier: "",
        threadIdentifier: fallbackThreadIdentifier,
        targetContentIdentifier: nil,
        userInfo: [:],
        interruption: .active,
        playsSound: false
    )

    /// `actionTag`: the key that opened the push, which tags a pairing alert so its Deny may act.
    static func make(serverId: String, plaintext: PushPlaintext, redacted: Bool, actionTag: PushActionTag?) -> Self {
        let fixed = fixedText(event: plaintext.event, kind: plaintext.kind)
        var userInfo = [
            "event": plaintext.event.rawValue,
            "serverId": serverId,
        ]
        if let sessionId = plaintext.sessionId { userInfo["sessionId"] = sessionId }
        if let kind = plaintext.kind { userInfo["kind"] = kind.rawValue }
        if let workspaceId = plaintext.workspaceId { userInfo["workspaceId"] = workspaceId }
        if let approvalId = plaintext.approvalId {
            userInfo["approvalId"] = approvalId
            if plaintext.event == .pairingApproval, let actionTag {
                userInfo.merge(actionTag.userInfo(serverId: serverId, approvalId: approvalId)) { _, tag in tag }
            }
        }
        if let deviceId = plaintext.deviceId { userInfo["deviceId"] = deviceId }
        if let plugin = plaintext.plugin { userInfo["plugin"] = plugin }
        if let providerId = plaintext.providerId { userInfo["providerId"] = providerId }
        let thread = threadIdentifier(for: plaintext)
        return Self(
            title: redacted ? fixed.title : plaintext.title,
            subtitle: redacted ? "" : (plaintext.subtitle ?? ""),
            body: redacted ? fixed.body : plaintext.body,
            categoryIdentifier: category(for: plaintext.event),
            threadIdentifier: thread,
            targetContentIdentifier: plaintext.sessionId
                ?? plaintext.approvalId
                ?? plaintext.deviceId
                ?? plaintext.plugin
                ?? plaintext.providerId,
            userInfo: userInfo,
            interruption: interruption(for: plaintext.event),
            playsSound: plaintext.event != .deviceEnrolled
        )
    }

    /// Redacted text comes only from `event` and `kind` (spec §2.6).
    static func fixedText(event: PushPlaintext.Event, kind: PushPlaintext.Kind?) -> (title: String, body: String) {
        switch event {
        case .blocked:
            switch kind ?? .question {
            case .permission: (String(localized: "Needs Approval"), String(localized: "Waiting for your approval."))
            case .question: (String(localized: "Question"), String(localized: "Waiting for your answer."))
            case .auth: (String(localized: "Sign-in Needed"), String(localized: "Waiting for you to sign in."))
            }
        case .error: (String(localized: "Session Failed"), String(localized: "Stopped with an error."))
        // The agent's own words stay out of a redacted alert.
        case .notify: (String(localized: "Agent Message"), String(localized: "Open Oppi to read it."))
        // Which session and stream stay out of a redacted alert.
        case .liveStreamStarted:
            (String(localized: "Live Stream Started"), String(localized: "An agent started a live stream."))
        case .pairingApproval:
            (String(localized: "Approve New Device?"), String(localized: "A new device is waiting for your approval."))
        case .deviceEnrolled:
            (String(localized: "New Device Paired"), String(localized: "A new device was paired with your server."))
        case .pluginDisabled:
            (String(localized: "Plugin Disabled"), String(localized: "A plugin crashed and was turned off."))
        case .vaultChanged:
            (
                String(localized: "Credential Vault"),
                String(localized: "A vault credential changed or is waiting for approval.")
            )
        }
    }

    private static func category(for event: PushPlaintext.Event) -> String {
        switch event {
        case .blocked: SessionNotificationCategory.sessionBlocked
        case .error: SessionNotificationCategory.sessionFailed
        case .notify: SessionNotificationCategory.agentMessage
        case .liveStreamStarted: SessionNotificationCategory.liveStreamStarted
        case .pairingApproval: SessionNotificationCategory.pairingApproval
        case .deviceEnrolled: SessionNotificationCategory.deviceEnrolled
        case .pluginDisabled: SessionNotificationCategory.pluginDisabled
        case .vaultChanged: SessionNotificationCategory.vaultChanged
        }
    }

    private static func interruption(for event: PushPlaintext.Event) -> Interruption {
        switch event {
        case .blocked, .pairingApproval: .timeSensitive
        case .deviceEnrolled, .error, .notify, .liveStreamStarted, .pluginDisabled, .vaultChanged: .active
        }
    }

    private static func threadIdentifier(for plaintext: PushPlaintext) -> String {
        switch plaintext.event {
        case .pairingApproval:
            plaintext.approvalId.map { "pairing:\($0)" } ?? ""
        case .deviceEnrolled:
            plaintext.deviceId.map { "device:\($0)" } ?? ""
        case .pluginDisabled:
            plaintext.plugin.map { "plugin_disabled:\($0)" } ?? ""
        case .vaultChanged:
            plaintext.providerId.map { "vault_changed:\($0)" } ?? ""
        case .blocked, .error, .notify, .liveStreamStarted:
            plaintext.sessionId ?? ""
        }
    }
}
