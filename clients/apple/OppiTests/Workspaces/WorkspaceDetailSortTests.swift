import Foundation
import SwiftUI
import Testing
@testable import Oppi

@Suite("Session list Your Turn sorting")
struct WorkspaceDetailSortTests {
    private let baseTime = Date(timeIntervalSince1970: 1_700_000_000)

    /// Your Turn rows as every session list sections them.
    private func yourTurn(
        _ entries: [SessionListEntry],
        hasAskInQueue: @escaping (String) -> Bool
    ) -> [SessionListEntry] {
        let attention = { (session: Session) in SessionListAttentionCounts(askCount: hasAskInQueue(session.id) ? 1 : 0) }
        return SessionInboxGrouping.split(
            items: entries,
            session: \.representative,
            attention: { attention($0.session) },
            sectionKind: { $0.sectionKind(attention: attention) },
            yourTurnOrder: { $0.yourTurnOrder(attention: attention) }
        ).yourTurn
    }

    private func yourTurnSorted(_ sessions: [Session], hasAskInQueue: @escaping (String) -> Bool) -> [Session] {
        yourTurn(SessionListEntries.flat(sessions), hasAskInQueue: hasAskInQueue).map(\.session)
    }

    /// A row that needs an answer stays above the rows that only report a result, however recently those
    /// settled; below that tier the row that started waiting most recently lists first.
    @Test func rowsThatNeedAnAnswerStayAboveTheRestAndThenTheNewestWaitLeads() {
        let approval = makeSession(id: "approval", program: wait(.blocked, kind: .permission, since: -600))
        let question = makeSession(id: "question", program: wait(.blocked, kind: .question, since: -60))
        let idle = makeSession(id: "idle", program: wait(.idle, since: -30))
        let done = makeSession(id: "done", program: wait(.done, since: -300))

        let sorted = yourTurnSorted([idle, approval, done, question], hasAskInQueue: { _ in false })

        #expect(sorted.map(\.id) == ["question", "approval", "idle", "done"])
    }

    /// Two rows whose wait began at the same moment hold one order, by id, so a pass never swaps them.
    @Test func equalWaitsSortById() {
        let b = makeSession(id: "b", program: wait(.done, since: -120))
        let a = makeSession(id: "a", program: wait(.idle, since: -120))

        let sorted = yourTurnSorted([b, a], hasAskInQueue: { _ in false })

        #expect(sorted.map(\.id) == ["a", "b"])
    }

    /// A thread takes the wait of the member that started it waiting most recently, so a crew whose
    /// worker asks a question stays above a row that settled since, however long ago it asked.
    @Test func threadSortsByTheWaitOfItsAskingChild() {
        let settledNewer = makeSession(id: "settled", program: wait(.idle, since: -30))
        let root = makeSession(id: "root", program: wait(.idle, since: -900))
        let child = makeSession(id: "child", parent: "root", program: wait(.blocked, kind: .question, since: -600))
        let sessions = [settledNewer, root, child]

        let rows = yourTurn(SessionListEntries.threads(listed: sessions, loaded: sessions), hasAskInQueue: { _ in false })

        #expect(rows.map(\.id) == ["root", "settled"])
    }

    /// A server that predates program status dates a row's wait by its own activity, so a pending ask
    /// still lists by when it arrived.
    @Test func aPendingAskDatesTheWaitWithoutProgramStatus() {
        let plain = makeSession(id: "plain", lastActivity: baseTime.addingTimeInterval(-120))
        let ask = makeSession(id: "ask", lastActivity: baseTime)

        let sorted = yourTurnSorted([plain, ask], hasAskInQueue: { $0 == "ask" })

        #expect(sorted.map(\.id) == ["ask", "plain"])
    }

    private func makeSession(
        id: String,
        parent: String? = nil,
        status: SessionStatus = .ready,
        createdAt: Date? = nil,
        lastActivity: Date? = nil,
        program: ProgramStatus? = nil
    ) -> Session {
        let created = createdAt ?? baseTime
        var session = Session(
            id: id,
            workspaceId: "ws1",
            workspaceName: "Test",
            name: "Session \(id)",
            status: status,
            createdAt: created,
            lastActivity: lastActivity ?? created,
            model: "test/model",
            messageCount: 0,
            tokens: TokenUsage(input: 0, output: 0),
            cost: 0
        )
        session.parentSessionId = parent
        session.programStatus = program
        return session
    }

    /// A program status whose state began `since` seconds from `baseTime`.
    private func wait(
        _ state: ProgramStatusState,
        kind: ProgramStatusKind? = nil,
        since offset: TimeInterval
    ) -> ProgramStatus {
        ProgramStatus(state: state, kind: kind, since: baseTime.addingTimeInterval(offset))
    }

    @Test func cancelledRefreshDoesNotPresentBlockingLoadError() {
        let cancels: [any Error] = [
            CancellationError(),
            URLError(.cancelled),
            NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled),
        ]
        for error in cancels {
            #expect(!WorkspaceDetailLoadErrorPolicy.shouldPresent(
                error: error,
                workspaceId: "ws-known",
                hadVisibleData: false,
                knownWorkspaceIds: ["ws-known"]
            ), "\(error)")
        }
    }

    @Test func timeoutAndUntrustedCertificateStillPresentBlockingLoadError() {
        let failures: [any Error] = [
            URLError(.timedOut),
            URLError(.serverCertificateUntrusted),
        ]
        for error in failures {
            #expect(WorkspaceDetailLoadErrorPolicy.shouldPresent(
                error: error,
                workspaceId: "ws-known",
                hadVisibleData: false,
                knownWorkspaceIds: ["ws-known"]
            ), "\(error)")
        }
    }

    @Test func knownWorkspaceNotFoundDoesNotPresentBlockingLoadError() {
        let shouldPresent = WorkspaceDetailLoadErrorPolicy.shouldPresent(
            error: APIError.server(status: 404, message: "Workspace not found"),
            workspaceId: "ws-known",
            hadVisibleData: false,
            knownWorkspaceIds: ["ws-known"]
        )

        #expect(!shouldPresent)
    }

    @Test func unknownWorkspaceNotFoundStillPresentsLoadError() {
        let shouldPresent = WorkspaceDetailLoadErrorPolicy.shouldPresent(
            error: APIError.server(status: 404, message: "Workspace not found"),
            workspaceId: "ws-missing",
            hadVisibleData: false,
            knownWorkspaceIds: ["ws-known"]
        )

        #expect(shouldPresent)
    }
}

@Suite("Workspace icon picker catalog")
struct WorkspaceIconPickerCatalogTests {
    @Test func emptySearchReturnsEveryCuratedSymbol() {
        #expect(IconSymbolCatalog.availableOptions(matching: "").count == IconSymbolCatalog.options.count)
    }

    @Test func searchMatchesLabelsAndSymbolNamesCaseInsensitively() {
        #expect(IconSymbolCatalog.availableOptions(matching: "CODE").contains { $0.symbolName == "chevron.left.forwardslash.chevron.right" })
        #expect(IconSymbolCatalog.availableOptions(matching: "branch").contains { $0.symbolName == "arrow.triangle.branch" })
    }

    @Test func unmatchedSearchReturnsNoSymbols() {
        #expect(IconSymbolCatalog.availableOptions(matching: "definitely-not-an-icon").isEmpty)
    }

    @Test func curatedSymbolsResolveToHumanFacingLabels() {
        #expect(IconSymbolCatalog.label(for: "chevron.left.forwardslash.chevron.right") == "Code")
        #expect(IconSymbolCatalog.label(for: "🧠") == nil)
    }
}

@Suite("Workspace Pi Resource Error Policy")
struct WorkspacePiResourceErrorPolicyTests {
    @Test func cancellationDoesNotPresentAsSettingsError() {
        #expect(!WorkspacePiResourceErrorPolicy.shouldPresent(CancellationError()))
        #expect(!WorkspacePiResourceErrorPolicy.shouldPresent(URLError(.cancelled)))
        #expect(!WorkspacePiResourceErrorPolicy.shouldPresent(
            NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        ))
    }

    @Test func nonCancellationErrorPresentsAsSettingsError() {
        #expect(WorkspacePiResourceErrorPolicy.shouldPresent(URLError(.notConnectedToInternet)))
        #expect(WorkspacePiResourceErrorPolicy.shouldPresent(URLError(.timedOut)))
        #expect(WorkspacePiResourceErrorPolicy.shouldPresent(URLError(.serverCertificateUntrusted)))
        #expect(WorkspacePiResourceErrorPolicy.shouldPresent(APIError.server(status: 500, message: "boom")))
    }
}
