import Foundation

/// UIKit-free attention-notification policy.
///
/// Local banners exist only for agent asks and for requests no chat shows as one. Every other session alert is a server push
/// (`SESSION_BLOCKED`, `SESSION_FAILED`, `AGENT_MESSAGE`, `LIVE_STREAM_STARTED`), and these
/// categories also route its tap to the session.
enum AttentionNotificationPolicy: Sendable {
    static let askCategoryId = SessionNotificationCategory.ask
    static let sessionBlockedCategoryId = SessionNotificationCategory.sessionBlocked
    static let sessionFailedCategoryId = SessionNotificationCategory.sessionFailed
    static let agentMessageCategoryId = SessionNotificationCategory.agentMessage
    static let liveStreamStartedCategoryId = SessionNotificationCategory.liveStreamStarted

    static let sessionCategoryIds = [
        askCategoryId,
        sessionBlockedCategoryId,
        sessionFailedCategoryId,
        agentMessageCategoryId,
        liveStreamStartedCategoryId,
    ]

    /// The pushes the server sends every device, even one with Oppi open.
    static let pushedToEveryDeviceCategoryIds: Set<String> = [
        sessionFailedCategoryId,
        agentMessageCategoryId,
        liveStreamStartedCategoryId,
    ]

    /// The server pushes a failed run, an agent's message, and a session's stream start to every
    /// device, even one with Oppi open, so the app shows them unless that session's chat is on
    /// screen. An agent's message is one it chose to send, so it shows over its own chat too.
    static func showsInForeground(categoryIdentifier: String, sessionIsOnScreen: Bool) -> Bool {
        guard pushedToEveryDeviceCategoryIds.contains(categoryIdentifier) else { return false }
        return categoryIdentifier == agentMessageCategoryId || !sessionIsOnScreen
    }

    static func shouldNotify(
        isAppActive: Bool,
        requestSessionId: String,
        activeSessionId: String?
    ) -> Bool {
        guard isAppActive else {
            return true
        }
        return requestSessionId != activeSessionId
    }

    /// Session id carried by a local ask banner or a remote session-event push.
    static func navigationSessionId(
        categoryIdentifier: String,
        userInfo: [AnyHashable: Any]
    ) -> String? {
        guard sessionCategoryIds.contains(categoryIdentifier) else { return nil }
        guard let sessionId = userInfo["sessionId"] as? String else {
            return nil
        }
        let trimmed = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func askRequestIdentifier(sessionId: String) -> String {
        "ask-\(sessionId)"
    }

    static func requestIdentifier(id: String) -> String {
        "request-\(id)"
    }

    /// The words the push of such a request has; a lock leaves the fixed ones.
    static func requestPayload(
        for request: RequestWaiting,
        serverId: String?,
        revealsText: Bool
    ) -> AttentionNotificationPayload {
        let fixed = PushAlertPresentation.fixedText(event: .blocked, kind: request.kind)
        var userInfo = ["kind": request.kind.rawValue, "sessionId": request.sessionId]
        userInfo["serverId"] = serverId
        userInfo["workspaceId"] = request.workspaceId
        userInfo["link"] = request.link
        return AttentionNotificationPayload(
            identifier: requestIdentifier(id: request.id),
            title: fixed.title,
            subtitle: "",
            body: revealsText ? request.title ?? fixed.body : fixed.body,
            categoryIdentifier: askCategoryId,
            userInfo: userInfo,
            threadIdentifier: request.sessionId,
            targetContentIdentifier: request.sessionId
        )
    }

    /// Body that names no question text.
    static func redactedAskBody(questionCount: Int) -> String {
        questionCount == 1
            ? String(localized: "Open Oppi to answer a question.")
            : String(localized: "Open Oppi to answer questions.")
    }

    /// - Parameter serverId: the server that owns the ask, so a tap opens the
    ///   session on that server even when another one is active.
    /// - Parameter revealsQuestionText: false while iOS App Lock is on, so the
    ///   banner, Lock Screen, and Notification Center never show the question.
    ///   Nor do they one of a project its server keeps private.
    static func askPayload(
        for ask: AskRequest,
        serverId: String? = nil,
        revealsQuestionText: Bool = true
    ) -> AttentionNotificationPayload {
        let questionCount = ask.questions.count
        let firstQuestion = ask.questions.first?.question.trimmingCharacters(in: .whitespacesAndNewlines)
        let body: String
        if revealsQuestionText, !ask.isPrivate, let firstQuestion, !firstQuestion.isEmpty {
            body = firstQuestion
        } else {
            body = redactedAskBody(questionCount: questionCount)
        }

        return AttentionNotificationPayload(
            identifier: askRequestIdentifier(sessionId: ask.sessionId),
            title: String(localized: "Question from agent"),
            subtitle: questionCount == 1 ? String(localized: "1 question") : "\(questionCount) questions",
            body: body,
            categoryIdentifier: askCategoryId,
            userInfo: [
                "kind": "ask",
                "askId": ask.id,
                "sessionId": ask.sessionId,
            ].merging(serverId.map { ["serverId": $0] } ?? [:]) { current, _ in current },
            threadIdentifier: ask.sessionId,
            targetContentIdentifier: ask.sessionId
        )
    }
}

struct AttentionNotificationPayload: Equatable, Sendable {
    let identifier: String
    let title: String
    let subtitle: String
    let body: String
    let categoryIdentifier: String
    let userInfo: [String: String]
    let threadIdentifier: String
    let targetContentIdentifier: String
}
