/// Composite key for ChatViewController's local review-comment load task.
///
/// Draft review comments are persisted by a local scope and session: a session's
/// workspace ID.
struct ReviewCommentLoadKey: Equatable {
    let localScopeId: String?
    let sessionId: String

    init(localScopeId: String?, sessionId: String) {
        self.localScopeId = localScopeId
        self.sessionId = sessionId
    }

    init(workspaceId: String?, sessionId: String) {
        self.init(localScopeId: workspaceId, sessionId: sessionId)
    }
}
