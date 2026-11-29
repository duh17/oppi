import Foundation
import Testing
@testable import Oppi

@Suite("SessionRowPresentationBuilder")
struct SessionRowPresentationBuilderTests {
    private func makeSession(
        id: String,
        status: SessionStatus = .stopped,
        model: String? = "openai/gpt-5.5",
        cost: Double = 1,
        filesChanged: Int = 0,
        compactions: Int = 0
    ) -> Session {
        let stats = SessionChangeStats(
            mutatingToolCalls: filesChanged,
            compactionCount: compactions,
            filesChanged: filesChanged,
            changedFiles: (0..<filesChanged).map { "file-\($0).swift" }
        )
        return Session(
            id: id,
            workspaceId: "ws1",
            workspaceName: "Workspace",
            name: "Session \(id)",
            status: status,
            createdAt: Date(timeIntervalSince1970: 1),
            lastActivity: Date(timeIntervalSince1970: 2),
            model: model,
            messageCount: 1,
            tokens: TokenUsage(input: 10, output: 5),
            cost: cost,
            changeStats: stats,
            contextTokens: nil,
            contextWindow: nil,
            firstMessage: "hello",
            lastMessage: nil,
            thinkingLevel: nil
        )
    }

    @Test func stoppedPresentationDoesNotRenderAttentionText() {
        let session = makeSession(id: "root", filesChanged: 3)
        let presentation = SessionRowPresentationBuilder.make(session: session)

        #expect(presentation.attentionText == nil)
        #expect(presentation.session.changeStats?.filesChanged == 3)
    }

    @Test func pendingAskPresentationShowsFirstQuestion() {
        let session = makeSession(id: "root", status: .busy)
        let ask = AskRequest(
            id: "ask-1",
            sessionId: session.id,
            questions: [AskQuestion(id: "q1", question: "Which branch should I use?", options: [], multiSelect: false)],
            allowCustom: true,
            timeout: nil
        )
        let presentation = SessionRowPresentationBuilder.make(session: session, pendingAsk: ask)

        #expect(presentation.attentionText == "question: Which branch should I use?")
    }

    /// The line under a waiting session's name names the same wait as its status badge.
    @Test(arguments: [
        (ProgramStatusKind.permission, SessionStatusKind.needsApproval, "approval pending"),
        (.question, .question, "question pending"),
        (.auth, .signIn, "sign-in pending"),
    ])
    func pendingRequestTextMatchesTheStatusBadge(kind: ProgramStatusKind, status: SessionStatusKind, text: String) {
        var session = makeSession(id: "root", status: .busy)
        session.programStatus = ProgramStatus(state: .blocked, kind: kind, since: Date())
        let presentation = SessionRowPresentationBuilder.make(session: session, pendingAskCount: 1)

        #expect(presentation.statusKind == status)
        #expect(presentation.attentionText == text)
    }

    @Test func workspaceContextIsTrimmedAndCarriedToRowPresentation() {
        let session = makeSession(id: "root", status: .ready)
        let presentation = SessionRowPresentationBuilder.make(
            session: session,
            workspaceContext: "  dotfiles  "
        )

        #expect(presentation.workspaceContext == "dotfiles")
    }

    @Test func attentionCountsUseSessionPendingCount() {
        let counts = SessionRowPresentationBuilder.attentionCounts(
            sessionId: "session-1",
            pendingAskCountForSession: { $0 == "session-1" ? 1 : 0 }
        )

        #expect(counts.askCount == 1)
    }

    /// Full sessions mark the durable engine with `serverDurable`, summaries with `engine`, and a
    /// cached copy keeps it. A row an older server stored for Oppi Control still decodes: durable,
    /// with no workspace route.
    @Test func durableEngineDecodesFromEitherShapeAndSurvivesTheCache() throws {
        let durable = try JSONDecoder().decode(
            Session.self,
            from: Data(#"{"id":"d1","status":"ready","createdAt":1000,"lastActivity":2000,"messageCount":0,"tokens":{"input":0,"output":0},"cost":0,"workspaceId":"ws-1","serverDurable":{"conversationId":3}}"#.utf8)
        )
        #expect(durable.engine == .durable)
        #expect(SessionInboxSessionRouting.routeScope(for: durable) == .workspace("ws-1"))
        let roundTrip = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(durable))
        #expect(roundTrip == durable)

        let summary = try JSONDecoder().decode(
            SessionSummary.self,
            from: Data(#"{"id":"d2","status":"ready","createdAt":1000,"lastActivity":2000,"messageCount":0,"tokens":{"input":0,"output":0},"cost":0,"workspaceId":"ws-1","engine":"durable"}"#.utf8)
        )
        #expect(summary.engine == .durable)

        let formerControl = try JSONDecoder().decode(
            Session.self,
            from: Data(#"{"id":"cc-1","name":"Oppi Control","status":"stopped","createdAt":1000,"lastActivity":2000,"messageCount":1,"tokens":{"input":0,"output":0},"cost":0,"serverDurable":{"conversationId":7,"role":"control"},"control":{"domain":"agents","intent":"create"}}"#.utf8)
        )
        #expect(formerControl.engine == .durable)
        #expect(SessionInboxSessionRouting.routeScope(for: formerControl) == nil)
    }

    @Test func modelSummaryUsesCatalogDisplayNameWhenPresent() {
        let session = makeSession(
            id: "mlx",
            model: "mlx-serve/ddalcu/Qwen3.8-Flash-Next-MLX-Serve-mixed-4-8bit"
        )
        let presentation = SessionRowPresentationBuilder.make(
            session: session,
            catalogModels: [
                ModelInfo(
                    id: "mlx-serve/ddalcu/Qwen3.8-Flash-Next-MLX-Serve-mixed-4-8bit",
                    name: "Qwen 3.8 Flash Next",
                    provider: "mlx-serve",
                    contextWindow: 200_000
                ),
            ]
        )

        #expect(presentation.modelSummaries.first?.label == "Qwen 3.8 Flash Next")
        #expect(presentation.modelSummaries.first?.provider == "mlx-serve")
    }

    @Test func modelSummaryUsesLastPathComponentWithoutCatalog() {
        let session = makeSession(
            id: "mlx",
            model: "mlx-serve/ddalcu/Qwen3.8-Flash-Next-MLX-Serve-mixed-4-8bit"
        )
        let presentation = SessionRowPresentationBuilder.make(session: session)

        #expect(presentation.modelSummaries.first?.label == "Qwen3.8-Flash-Next-MLX-Serve-mixed-4-8bit")
    }
}
