import Observation
import UIKit

/// The comments of one chat's review that its server keeps (`capabilities.reviewComments`), as this chat's diffs show
/// them. Its own drafts are staged comments whose place is the server, so the staged-comment button, its sheet and
/// Send work on them as they are. Every change goes to the server; what it answers, or tells by itself, is shown.
@MainActor @Observable
final class SharedReview: ReviewCommentStashHandling {
    private let sessionId: String
    @ObservationIgnored private let api: () -> APIClient?
    private(set) var comments: [SharedReviewComment] = []
    /// The Send under way or without an answer, and what it sends. Pi's server may have it all the same: the same
    /// drafts go by the same id again, which makes it one message, and others by a new one.
    @ObservationIgnored private var sending: (id: String, drafts: [ReviewComment])?

    init(sessionId: String, api: @escaping () -> APIClient?) {
        self.sessionId = sessionId
        self.api = api
    }

    func take(_ comments: [SharedReviewComment]) {
        if comments != self.comments { self.comments = comments }
    }

    /// Makes `change`; nil once the server has it, else why not.
    @discardableResult
    func make(_ change: SharedReviewChange) async -> String? {
        guard let api = api() else { return String(localized: "Server is offline.") }
        do {
            take(try await api.changeReviewComments(sessionId: sessionId, change))
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: Staged comments

    var stagedCount: Int { comments.count { $0.mine && $0.state == .draft } }

    var stagedComments: [ReviewComment] {
        comments.filter { $0.mine && $0.state == .draft }.map { comment in
            ReviewComment(
                id: comment.id, workspaceId: "", sessionId: sessionId, author: .human, status: .staged, body: comment.body,
                reference: ReviewCommentReference(
                    source: .gitDiff, path: comment.path, side: comment.side.rawValue,
                    startLine: comment.line, endLine: comment.endLine, selectedText: comment.quote.joined(separator: "\n")
                ),
                createdAt: comment.at, updatedAt: comment.at
            )
        }
    }

    func update(_ comment: ReviewComment, body: String) async -> String? {
        await make(.init(action: "edit", comment: comment.id, body: body))
    }

    func delete(_ comment: ReviewComment) async {
        await make(.init(action: "remove", comment: comment.id))
    }

    var sendStaged: ReviewCommentStashSendAction? {
        ReviewCommentStashSendAction(
            title: { [weak self] in
                let count = self?.stagedCount ?? 0
                return count == 1 ? String(localized: "Send 1 comment") : String(localized: "Send \(count) comments")
            },
            perform: { [weak self] sheet in
                let failure = await self?.send()
                if failure == nil { TransientConfirmationPill.show(String(localized: "Comments Sent"), in: sheet.view) }
                return failure
            }
        )
    }

    private func send() async -> String? {
        let drafts = stagedComments
        let id = sending.flatMap { $0.drafts == drafts ? $0.id : nil } ?? UUID().uuidString
        sending = (id, drafts)
        return await make(.init(action: "send", requestId: id))
    }

    // MARK: Writing

    /// `chat`'s comment router for a diff whose comments are kept here: Comment saves the selected lines, of `commit`
    /// or else of the uncommitted changes.
    func router(like chat: ReviewCommentSelectionRouter, commit: String? = nil, on screen: UIViewController) -> ReviewCommentSelectionRouter {
        router(like: chat, on: screen) { body, request in
            guard let lines = request.diffLines else { return nil }
            return SharedReviewChange(
                action: "comment", body: body, path: request.source.filePath, side: lines.side,
                line: lines.line, quote: lines.quote, commit: commit
            )
        }
    }

    private func router(
        like chat: ReviewCommentSelectionRouter,
        on screen: UIViewController,
        change: @escaping (String, ReviewCommentSelectionRequest) -> SharedReviewChange?
    ) -> ReviewCommentSelectionRouter {
        ReviewCommentSelectionRouter(
            dispatch: { _ in },
            inlineSave: { [self, weak screen] body, request in
                guard let change = change(body, request) else { return false }
                guard let failure = await make(change) else { return true }
                screen?.errorAlerts.show(title: String(localized: "Comment Not Saved"), message: failure)
                return false
            },
            inlineQuickComments: chat.inlineQuickComments,
            voiceInputManager: chat.voiceInputManager,
            stash: self
        )
    }

    /// Shows the comments on `path` in `reader`, a diff on `screen`.
    func show(on path: String, in reader: DiffReaderView, like chat: ReviewCommentSelectionRouter, on screen: UIViewController) {
        reader.setThreads(SharedReviewThread.on(path, in: comments)) { [self, weak screen] thread, isOutdated, onResize in
            let card = card(thread, isOutdated: isOutdated, like: chat, on: screen)
            card.onResize = onResize
            return card
        }
    }

    private func card(
        _ thread: SharedReviewThread, isOutdated: Bool, like chat: ReviewCommentSelectionRouter, on screen: UIViewController?
    ) -> SharedReviewThreadView {
        let card = SharedReviewThreadView(thread: thread, isOutdated: isOutdated)
        card.perform = { [self, weak card, weak screen] action in
            guard let card, let screen else { return }
            switch action {
            case .remove(let comment):
                run(.init(action: "remove", comment: comment.id), on: screen)
            case .resolve(let resolved):
                run(.init(action: "resolve", comment: thread.start.id, resolved: resolved), on: screen)
            case .reply:
                write(from: card, like: chat, on: screen) { .init(action: "reply", comment: thread.start.id, body: $0) }
            case .edit(let comment):
                write(from: card, like: chat, on: screen, text: comment.body) { .init(action: "edit", comment: comment.id, body: $0) }
            }
        }
        return card
    }

    private func run(_ change: SharedReviewChange, on screen: UIViewController) {
        Task { [weak screen] in
            guard let failure = await make(change) else { return }
            screen?.errorAlerts.show(title: String(localized: "Comment Not Changed"), message: failure)
        }
    }

    private func write(
        from source: UIView, like chat: ReviewCommentSelectionRouter, on screen: UIViewController, text: String = "",
        change: @escaping (String) -> SharedReviewChange
    ) {
        ReviewCommentInlineDraftPresenter.present(
            sourceView: source,
            anchorRect: source.bounds,
            request: ReviewCommentSelectionRequest(selectedText: "", source: .init(sessionId: sessionId, surface: .fullScreenDiff)),
            router: router(like: chat, on: screen) { body, _ in change(body) },
            text: text
        )
    }
}

extension APIClient {
    /// One change of a session's comments on its diffs; answers all of them. A Send asks first who may get them.
    func changeReviewComments(sessionId: String, _ change: SharedReviewChange) async throws -> [SharedReviewComment] {
        struct Answer: Decodable { let comments: [SharedReviewComment] }
        let path = "/sessions/\(sessionId)/review"
        guard change.action == "send" else { return try await post(path, body: change, as: Answer.self).comments }
        return try await AISharingGate.sending(with: aiSharing) {
            var change = change
            change.sharing = try sharingToSend()
            return try await post(path, body: change, as: Answer.self).comments
        }
    }
}
