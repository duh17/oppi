import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// A usage-limit error of the plan paying for the session's model offers the plan's usage page, whichever way the
/// error carries it: the provider's error body in its text, or the code a host read from that body beside it.
@MainActor
@Suite("Usage-limit error rows")
struct UsageLimitErrorRowTests {
    private static let usageURL = URL(string: "https://plan.example/usage")
    private static let plan = ProviderSignInPresentation(
        actionTitle: "Continue with Plan",
        planLabel: "Using plan",
        notice: nil,
        manageUsageUrl: "https://plan.example/usage",
        usageLimitErrorCodes: ["plan_usage_limit_exceeded"]
    )

    @Test("Offers Manage usage on the plan's usage-limit errors, redrawn once the plan arrives, and on no other error")
    func usageLimitErrorsOfferManageUsage() throws {
        let harness = makeTimelineHarness(sessionId: "s-usage")
        let reducer = harness.reducer
        // The provider's own error body in the text, with a generic code.
        reducer.process(.error(
            sessionId: "s-usage",
            message: #"API error (429): {"error":{"message":"You have reached your usage limit.","code":"plan_usage_limit_exceeded"}}"#,
            code: "model_error"
        ))
        // A host (a server or This iPhone): the readable message, and the provider's code beside it.
        reducer.process(.error(sessionId: "s-usage", message: "You have reached your usage limit.", code: "plan_usage_limit_exceeded"))
        reducer.process(.error(sessionId: "s-usage", message: "API error (500): upstream failed", code: "model_error"))
        let ids = reducer.items.map(\.id)
        #expect(reducer.items.count == 3)

        harness.applyReducerState()
        #expect(manageUsageShown(harness, rows: ids.count) == [false, false, false])

        var configuration = makeTimelineConfiguration(
            items: reducer.items,
            sessionId: "s-usage",
            reducer: reducer,
            toolOutputStore: reducer.toolOutputStore,
            toolArgsStore: reducer.toolArgsStore,
            toolSegmentStore: reducer.toolSegmentStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        configuration.usagePlan = Self.plan
        harness.coordinator.update(configuration: configuration, collectionView: harness.collectionView)

        let urls = reducer.items.map { harness.coordinator.errorRowConfiguration(itemID: $0.id, item: $0)?.manageUsageURL }
        #expect(urls == [Self.usageURL, Self.usageURL, nil])
        #expect(manageUsageShown(harness, rows: ids.count) == [true, true, false])
    }

    @Test("Only error rows with an error code trigger loading provider plans")
    func onlyCodedErrorsTriggerPlanLoad() throws {
        let harness = makeTimelineHarness(sessionId: "s-coded-only")
        let reducer = harness.reducer
        reducer.process(.error(sessionId: "s-coded-only", message: "Connection lost", code: nil))
        reducer.process(.error(sessionId: "s-coded-only", message: "Limit hit", code: "plan_usage_limit_exceeded"))
        let uncoded = try #require(reducer.items.first)
        let coded = try #require(reducer.items.last)

        var loadCalls = 0
        var configuration = makeTimelineConfiguration(
            items: reducer.items,
            sessionId: "s-coded-only",
            reducer: reducer,
            toolOutputStore: reducer.toolOutputStore,
            toolArgsStore: reducer.toolArgsStore,
            toolSegmentStore: reducer.toolSegmentStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        configuration.onErrorRowShown = { loadCalls += 1 }
        harness.coordinator.update(configuration: configuration, collectionView: harness.collectionView)

        loadCalls = 0
        _ = harness.coordinator.errorRowConfiguration(itemID: uncoded.id, item: uncoded)
        #expect(loadCalls == 0)

        _ = harness.coordinator.errorRowConfiguration(itemID: coded.id, item: coded)
        #expect(loadCalls == 1)
    }

    @Test("A failed provider-plan read is remembered until the chat is reopened")
    func failedPlanLoadIsRememberedUntilReload() async throws {
        let host = "plan-fail-\(UUID().uuidString.lowercased()).test"
        let requestCount = OSAllocatedUnfairLock(initialState: 0)
        let routes = TestURLProtocol.routeScope { request in
            guard request.url?.host == host else { throw URLError(.badURL) }
            requestCount.withLock { $0 += 1 }
            throw URLError(.cannotConnectToHost)
        }
        defer { routes.end() }

        let connection = ServerConnection()
        let apiClient = makeTestURLProtocolClient(host: host)
        let chat = ChatViewController(
            sessionId: "s-plan-fail",
            connection: connection,
            navigation: SceneNavigation(),
            apiClient: apiClient
        )

        chat.loadProviderPlansIfNeeded()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            chat.model.providerPlansTask == nil && chat.model.providerPlansLoadFailed
        })
        #expect(requestCount.withLock { $0 } == 1)

        // A second error row in the same chat must not refetch after the failed read.
        chat.loadProviderPlansIfNeeded()
        #expect(chat.model.providerPlansTask == nil)
        #expect(requestCount.withLock { $0 } == 1)
    }

    @Test("TimelineReducer clears errorCodes when error items are removed, restated, or rebuilt away")
    func errorCodesClearedWhenErrorItemsAreRemoved() throws {
        let reducer = TimelineReducer()
        reducer.process(.error(sessionId: "s-err", message: "Removed error", code: "err_removed"))
        let removedID = try #require(reducer.items.last?.id)
        #expect(reducer.errorCode(for: removedID) == "err_removed")

        reducer.removeItem(id: removedID)
        #expect(reducer.errorCode(for: removedID) == nil)

        reducer.process(.error(sessionId: "s-err", message: "Restated error", code: "err_restated"))
        let restatedID = try #require(reducer.items.last?.id)
        reducer.process(.error(sessionId: "s-err", message: "Kept error", code: "err_kept"))
        let keptID = try #require(reducer.items.last?.id)

        let restatingEvent = TraceEvent(
            id: "entry-1",
            type: .system,
            timestamp: "2026-01-01T00:00:00Z",
            text: "Restated error",
            presentation: TraceEventPresentation(
                kind: "error",
                title: "Error",
                subtitle: nil,
                status: nil,
                body: "Restated error",
                fields: nil,
                accent: "error"
            )
        )
        reducer.applyConversationCommitted([restatingEvent])
        #expect(reducer.errorCode(for: restatedID) == nil)
        #expect(reducer.errorCode(for: keptID) == "err_kept")

        let replacement = TraceEvent(
            id: "entry-2",
            type: .user,
            timestamp: "2026-01-01T00:00:01Z",
            text: "Fresh session"
        )
        reducer.loadSession([replacement], preserveOrphans: false)
        #expect(reducer.errorCode(for: keptID) == nil)
    }

    private func manageUsageShown(_ harness: TimelineTestHarness, rows: Int) -> [Bool] {
        (0..<rows).map { index in
            guard let cell = try? configuredTimelineCell(in: harness.collectionView, item: index),
                  let button = timelineAllViews(in: cell.contentView)
                      .first(where: { $0.accessibilityIdentifier == "timeline.error.manageUsage" })
            else { return false }
            return !button.isHidden
        }
    }
}
