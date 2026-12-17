import Foundation
import Testing
import UIKit
@testable import Oppi

/// The Send of a reader's staged-comments sheet: the comments go to the chat they were
/// staged from as the composer sends them, clear only once the server took them, and stay
/// with a reason when they did not go. A stash with no chat has no Send.
@Suite("Review comment stash send")
@MainActor
struct ReviewCommentStashSendTests {
    // MARK: Chat send

    @Test func sendsTheStagedCommentsAndClearsOnlyThoseOnceAcknowledged() async throws {
        let (connection, pipe) = makeEventFlowAckTestConnection(sessionId: "origin", timeout: .seconds(2))
        connection.setSplitStreamCapabilitiesForTesting(sessionStream: true, promptContext: true)
        let origin = try makeComments(sessionId: "origin", bodies: ["Rename total.", "Guard the empty case."])
        let sentIds = origin.stagedCommentIds
        var sent: [ClientMessage] = []
        connection._sendMessageForTesting = { message in
            sent.append(message)
            guard case .prompt(_, _, _, _, let requestId?, let clientTurnId?) = message else { return }
            // Staged while the send waits for the server: not part of it, so it stays.
            stage("Also check the refund path.", on: origin, sessionId: "origin")
            pipe.handle(
                .turnAck(command: "prompt", clientTurnId: clientTurnId, stage: .dispatched, requestId: requestId, duplicate: false),
                sessionId: "origin"
            )
        }

        let failure = await ChatViewController.sendStagedReviewComments(
            origin,
            context: origin.contextItems(),
            actionHandler: ChatActionHandler(),
            isBusy: false,
            busyStreamingBehavior: .steer,
            connection: connection,
            reducer: pipe.reducer,
            sessionId: "origin"
        )

        #expect(failure == nil)
        #expect(sent.count == 1)
        guard case .prompt(let text, let attachments, let context?, let behavior, _, _) = try #require(sent.first) else {
            Issue.record("Expected one prompt, got \(sent)")
            return
        }
        // The composer's shape for comments sent with no words: context items and no text.
        #expect(text.isEmpty)
        #expect(attachments == nil)
        #expect(behavior == nil)
        #expect(context.map(\.id) == sentIds)
        #expect(context.map(\.note) == ["Rename total.", "Guard the empty case."])
        #expect(origin.stagedComments.map(\.body) == ["Also check the refund path."], "Cleared the wrong comments")
        guard case .userMessage(_, _, _, _, let rowContext) = pipe.reducer.items.first else {
            Issue.record("The origin chat shows no user row: \(pipe.reducer.items)")
            return
        }
        #expect(rowContext.map(\.id) == sentIds)
    }

    @Test func aFailedSendKeepsEveryCommentAndSaysWhy() async throws {
        struct Dropped: LocalizedError {
            var errorDescription: String? { "The connection dropped." }
        }
        let connection = ServerConnection()
        connection._setActiveSessionIdForTesting("origin")
        connection.setSplitStreamCapabilitiesForTesting(sessionStream: true, promptContext: true)
        connection._sendMessageForTesting = { _ in throw Dropped() }
        connection._turnSendRetryDelayForTesting = .milliseconds(1)
        let origin = try makeComments(sessionId: "origin", bodies: ["Rename total."])
        let reducer = TimelineReducer()

        let failure = await ChatViewController.sendStagedReviewComments(
            origin,
            context: origin.contextItems(),
            actionHandler: ChatActionHandler(),
            isBusy: false,
            busyStreamingBehavior: .steer,
            connection: connection,
            reducer: reducer,
            sessionId: "origin"
        )

        #expect(failure?.contains("The connection dropped.") == true, "The sheet hides why: \(failure ?? "nil")")
        #expect(origin.stagedComments.map(\.body) == ["Rename total."])
    }

    /// A refusal the server names reads as the notice the composer would show, since the
    /// sheet hides the chat.
    @Test func aRefusalTheServerNamesReachesTheSheetInTheAppsWords() async throws {
        let (connection, _) = makeEventFlowAckTestConnection(sessionId: "origin", timeout: .seconds(2))
        connection.setSplitStreamCapabilitiesForTesting(sessionStream: true, promptContext: true)
        connection._sendMessageForTesting = { message in
            guard case .prompt(_, _, _, _, let requestId?, _) = message else { return }
            connection.routeStreamMessage(StreamMessage(
                sessionId: "origin",
                seq: 1,
                currentSeq: nil,
                message: .commandResult(
                    command: "prompt", requestId: requestId, success: false, data: nil,
                    error: "No API key found. Use /login.", code: "model_provider_required"
                )
            ))
        }
        let origin = try makeComments(sessionId: "origin", bodies: ["Rename total."])

        let failure = await ChatViewController.sendStagedReviewComments(
            origin,
            context: origin.contextItems(),
            actionHandler: ChatActionHandler(),
            isBusy: false,
            busyStreamingBehavior: .steer,
            connection: connection,
            reducer: TimelineReducer(),
            sessionId: "origin"
        )

        #expect(failure == TurnRefusalNotice(code: "model_provider_required")?.message)
        #expect(origin.stagedCount == 1)
    }

    @Test func aServerThatDropsCommentsIsNeverSentThem() async throws {
        let connection = ServerConnection()
        connection.setSplitStreamCapabilitiesForTesting(sessionStream: true)
        var sent: [ClientMessage] = []
        connection._sendMessageForTesting = { sent.append($0) }
        let origin = try makeComments(sessionId: "origin", bodies: ["Rename total."])
        let context = origin.contextItems()

        let failure = await ChatViewController.sendStagedReviewComments(
            origin,
            context: context,
            actionHandler: ChatActionHandler(),
            isBusy: false,
            busyStreamingBehavior: .steer,
            connection: connection,
            reducer: TimelineReducer(),
            sessionId: "origin"
        )

        #expect(failure == connection.promptContextSendRefusal(context))
        #expect(failure != nil)
        #expect(sent.isEmpty)
        #expect(origin.stagedCount == 1)
    }

    /// The chat's own action, as the reader's sheet calls it: an answer of "nothing went
    /// wrong" must reach the sheet as success, or the sheet stays open over cleared comments.
    @Test func aChatsSendReportsSuccessToTheSheet() async throws {
        let sessionId = "session-\(UUID().uuidString)"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        let chat = ChatViewController(
            sessionId: sessionId,
            connection: connection,
            navigation: SceneNavigation(),
            historyPort: FakeChatSessionHistory()
        )
        let send = try #require(chat.reviewComments.sendStaged, "A chat offers its readers no Send")
        // Nothing staged: the chat has nothing to send and nothing failed.
        let failure = await send.perform(UIViewController())
        #expect(failure == nil)
        chat.sessionManager.cleanup()
    }

    // MARK: Sheet over a reader

    @Test func theReadersSheetSendsThroughItsStashAndCloses() async throws {
        let origin = try makeComments(sessionId: "origin", bodies: ["Rename total."])
        var sentTo: [String] = []
        origin.sendStaged = ReviewCommentStashSendAction(title: { "Send" }, perform: { _ in
            sentTo.append("origin")
            return nil
        })
        let reader = ReaderRig(stash: origin)
        defer { reader.close() }

        let sheet = try await reader.openSheet()
        let send = try #require(sheet.navigationItem.rightBarButtonItem)
        #expect(send.accessibilityIdentifier == "reviewComments.stash.send")
        send.primaryAction?.performWithSender(nil, target: nil)

        #expect(await waitForMainActorCondition { reader.host.presentedViewController == nil })
        #expect(sentTo == ["origin"])
    }

    /// While the comments are on their way a spinner holds Send's place, and no row can be
    /// edited (the edit would clear with the sent comment) or removed (it is already sent).
    @Test func whileSendingTheRowsAreLockedAndASpinnerShows() async throws {
        let origin = try makeComments(sessionId: "origin", bodies: ["Rename total."])
        var answer: CheckedContinuation<String?, Never>?
        origin.sendStaged = ReviewCommentStashSendAction(title: { "Send" }, perform: { _ in
            await withCheckedContinuation { answer = $0 }
        })
        let reader = ReaderRig(stash: origin)
        defer { reader.close() }

        let sheet = try await reader.openSheet()
        try #require(sheet.navigationItem.rightBarButtonItem).primaryAction?.performWithSender(nil, target: nil)
        #expect(await waitForMainActorCondition { answer != nil })
        sheet.updatePropertiesIfNeeded()

        #expect(sheet.navigationItem.rightBarButtonItem?.accessibilityIdentifier == "reviewComments.stash.sending")
        let rowActions = Self.rowActions(in: sheet)
        #expect(rowActions.count == 3)
        #expect(rowActions.allSatisfy { !$0.isEnabled }, "A row can still be edited or removed mid-send")
        for action in rowActions { action.sendActions(for: .touchUpInside) }
        sheet.updatePropertiesIfNeeded()
        #expect(origin.stagedCount == 1, "A comment on its way was removed")
        #expect(sheet.title != "Edit Comment", "A comment on its way opened in the editor")

        answer?.resume(returning: "Not sent.")
        #expect(await waitForMainActorCondition {
            sheet.updatePropertiesIfNeeded()
            return sheet.navigationItem.rightBarButtonItem?.accessibilityIdentifier == "reviewComments.stash.send"
        })
        #expect(Self.rowActions(in: sheet).allSatisfy { $0.isEnabled }, "The rows stayed locked after the send")
    }

    @Test func aRefusedSendKeepsTheSheetOpenWithTheReason() async throws {
        let origin = try makeComments(sessionId: "origin", bodies: ["Rename total."])
        let reason = "The comments were not sent."
        var attempts = 0
        origin.sendStaged = ReviewCommentStashSendAction(title: { "Send" }, perform: { _ in
            attempts += 1
            return reason
        })
        let reader = ReaderRig(stash: origin)
        defer { reader.close() }

        let sheet = try await reader.openSheet()
        let send = try #require(sheet.navigationItem.rightBarButtonItem)
        send.primaryAction?.performWithSender(nil, target: nil)

        let error = await waitForMainActorCondition {
            sheet.updatePropertiesIfNeeded()
            sheet.view.layoutIfNeeded()
            return Self.sendError(in: sheet)?.text == reason
        }
        #expect(error, "The sheet did not show why the comments stayed")
        #expect(Self.sendError(in: sheet).map(timelineViewIsVisible) == true)
        #expect(reader.host.presentedViewController != nil, "A failed send closed the sheet")
        #expect(origin.stagedCount == 1)
        #expect(attempts == 1)
        #expect(sheet.navigationItem.rightBarButtonItem?.isEnabled == true, "Send stayed off after the failure")
    }

    /// A control document's comments belong to no chat: the sheet only edits them.
    @Test func aStashWithNoChatHasNoSend() async throws {
        let comments = try makeComments(sessionId: "draft", bodies: ["Tighten this."])
        let reader = ReaderRig(stash: comments)
        defer { reader.close() }

        let sheet = try await reader.openSheet()
        #expect(sheet.navigationItem.rightBarButtonItem == nil)
        #expect(sheet.navigationItem.leftBarButtonItem?.accessibilityLabel == "Close")
    }

    /// Each row's Edit, Remove and body.
    private static func rowActions(in sheet: UIViewController) -> [UIControl] {
        timelineAllViews(in: sheet.view).compactMap { $0 as? UIControl }.filter {
            ["Edit review comment", "Remove review comment"].contains($0.accessibilityLabel)
        }
    }

    private static func sendError(in sheet: UIViewController) -> UILabel? {
        timelineAllViews(in: sheet.view).compactMap { $0 as? UILabel }.first {
            $0.accessibilityIdentifier == "reviewComments.stash.sendError"
        }
    }
}

/// A reader screen in a window with the staged-comment button over it.
@MainActor
private final class ReaderRig {
    let host = UIViewController()
    let button = ReviewCommentStashFloatingButton()
    private let window: UIWindow

    init(stash: ChatReviewCommentsController) {
        host.loadViewIfNeeded()
        window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.traitOverrides.appRootEnvironment = makeTestAppRoot()
        window.rootViewController = host
        window.makeKeyAndVisible()
        button.update(on: host.view, presenter: host, stash: stash, leadingAccessoryCount: 0, palette: ThemeID.dark.palette)
    }

    func openSheet() async throws -> ReviewCommentStashViewController {
        button.openSheet()
        let shown = await waitForMainActorCondition {
            (self.host.presentedViewController as? UINavigationController)?.topViewController is ReviewCommentStashViewController
        }
        try #require(shown, "The comments sheet never opened")
        let sheet = try #require(
            (host.presentedViewController as? UINavigationController)?.topViewController as? ReviewCommentStashViewController
        )
        sheet.updatePropertiesIfNeeded()
        return sheet
    }

    func close() {
        host.presentedViewController?.dismiss(animated: false)
        window.isHidden = true
    }
}

@MainActor
private func makeComments(sessionId: String, bodies: [String]) throws -> ChatReviewCommentsController {
    let suiteName = "ReviewCommentStashSendTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    let comments = ChatReviewCommentsController(store: ReviewCommentStore(defaults: defaults, keyPrefix: suiteName))
    comments.load(localScopeId: "workspace-1", sessionId: sessionId)
    for body in bodies { stage(body, on: comments, sessionId: sessionId) }
    return comments
}

@MainActor
private func stage(_ body: String, on comments: ChatReviewCommentsController, sessionId: String) {
    #expect(comments.save(
        body: body,
        request: ReviewCommentSelectionRequest(
            selectedText: "let total = items.count",
            source: ReviewCommentSourceContext(
                sessionId: sessionId,
                surface: .fullScreenCode,
                filePath: "Sources/Checkout/App.swift"
            )
        ),
        localScopeId: "workspace-1",
        sessionId: sessionId
    ) == nil)
}
