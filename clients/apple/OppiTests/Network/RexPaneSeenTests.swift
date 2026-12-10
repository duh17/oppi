import Foundation
import Testing
@testable import Oppi

/// Per-pane seen tracking for Rex panes: finished/errored panes keep unseen
/// green/red indicators until viewed, settle to Idle once opened, and light up
/// again when a subsequent run finishes.
@Suite("Rex pane seen state")
@MainActor
struct RexPaneSeenTests {
    private func record(
        _ state: ProgramStatusState,
        id: String = "",
        kind: ProgramStatusKind? = nil,
        app: String = "agy",
        updatedAt: Date? = nil
    ) -> SSHTerminalPaneRecord {
        SSHTerminalPaneRecord(id: id, state: state, kind: kind, app: app, updatedAt: updatedAt)
    }

    private func pane(_ block: String, _ records: [SSHTerminalPaneRecord]) -> RexSnapshot.Pane {
        RexSnapshot.Pane(blockID: block, label: "shell", title: block, pwd: nil, records: records)
    }

    private func session(_ id: String, panes: [RexSnapshot.Pane]) -> RexSnapshot.Session {
        RexSnapshot.Session(
            sessionID: id,
            label: id,
            activeWindowID: "w0",
            windows: [RexSnapshot.Window(windowID: "w0", label: nil, focusedBlockID: panes.first?.blockID, panes: panes)]
        )
    }

    @Test func finishedAndErroredPanesShowUnseenUntilMarkedSeenAndLightUpAgainOnNextRun() {
        let store = RexPaneSeenStore(defaults: nil)
        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 2_000)
        let t3 = Date(timeIntervalSince1970: 3_000)

        let donePane = pane("b1", [record(.done, updatedAt: t1)])
        let errorPane = pane("b2", [record(.error, updatedAt: t1)])

        // Never viewed: unseen green/red indicators show.
        #expect(donePane.status(seenAt: store.seenAt(sessionID: "s1", blockID: "b1")) == .done)
        #expect(errorPane.status(seenAt: store.seenAt(sessionID: "s1", blockID: "b2")) == .error)

        // Mark b1 seen; b1 settles to idle while unviewed b2 remains error.
        store.markSeen(sessionID: "s1", blockID: "b1", outcomeAt: t1, now: t2)
        #expect(donePane.status(seenAt: store.seenAt(sessionID: "s1", blockID: "b1")) == .idle)
        #expect(errorPane.status(seenAt: store.seenAt(sessionID: "s1", blockID: "b2")) == .error)

        // A new outcome finishing after the last view becomes unseen again.
        let newerDone = pane("b1", [record(.done, updatedAt: t3)])
        #expect(newerDone.status(seenAt: store.seenAt(sessionID: "s1", blockID: "b1")) == .done)

        // Host clock ahead of device clock still marks seen cleanly via `outcomeAt`.
        let futureHostTime = Date(timeIntervalSince1970: 5_000)
        let skewedPane = pane("b2", [record(.error, updatedAt: futureHostTime)])
        store.markSeen(sessionID: "s1", blockID: "b2", outcomeAt: futureHostTime, now: t2)
        #expect(skewedPane.status(seenAt: store.seenAt(sessionID: "s1", blockID: "b2")) == .idle)
    }

    @Test func setViewingTracksMultipleViewersAndMarksOutgoingPaneSeen() {
        let store = RexPaneSeenStore(defaults: nil)
        let viewerA = UUID()
        let viewerB = UUID()
        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 2_000)
        let t3 = Date(timeIntervalSince1970: 3_000)

        store.setViewing(sessionID: "s1", blockID: "b1", viewer: viewerA, outcomeAt: t1, now: t1)
        store.setViewing(sessionID: "s1", blockID: "b2", viewer: viewerB, outcomeAt: t1, now: t1)
        #expect(store.seenAt(sessionID: "s1", blockID: "b1") == .distantFuture)
        #expect(store.seenAt(sessionID: "s1", blockID: "b2") == .distantFuture)

        // Viewer A switches from b1 to b3: b1 is marked seen at t2, viewer B still views b2.
        store.setViewing(sessionID: "s1", blockID: "b3", viewer: viewerA, outcomeAt: t2, previousOutcomeAt: t2, now: t2)
        #expect(store.seenAt(sessionID: "s1", blockID: "b1") == t2)
        #expect(store.seenAt(sessionID: "s1", blockID: "b2") == .distantFuture)
        #expect(store.seenAt(sessionID: "s1", blockID: "b3") == .distantFuture)

        // Leaving clears viewer A; an outcome arriving after leaving is unseen.
        store.setViewing(sessionID: nil, blockID: nil, viewer: viewerA, previousOutcomeAt: t2, now: t2)
        #expect(store.seenAt(sessionID: "s1", blockID: "b3") == t2)
        let afterLeave = pane("b3", [record(.done, updatedAt: t3)])
        #expect(afterLeave.status(seenAt: store.seenAt(sessionID: "s1", blockID: "b3")) == .done)
    }

    @Test func rexListAndPanelReflectPerPaneSeenState() throws {
        let store = RexPaneSeenStore(defaults: nil)
        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 2_000)
        let snapshot = RexSnapshot(sessions: [
            session("s1", panes: [
                pane("b1", [record(.done, updatedAt: t1)]),
                pane("b2", [record(.error, updatedAt: t1)]),
            ]),
        ])
        let seenAt: (String, String) -> Date? = { store.seenAt(sessionID: $0, blockID: $1) }

        // Before viewing either pane: b1 is Done, b2 is Error, session rolls up to Error.
        let beforeRows = SSHTerminalRexListRow.rows(hostName: "studio", state: .init(snapshot: snapshot), seenAt: seenAt)
        let beforeSession = beforeRows.compactMap { if case .session(let s) = $0.kind { s } else { nil } }.first
        let beforePanes = beforeRows.compactMap { if case .pane(let p) = $0.kind { p } else { nil } }
        #expect(beforeSession?.status == .known(.error))
        #expect(beforePanes.map(\.status) == [.known(.done), .known(.error)])

        // View b2 (the errored pane): b2 settles to Idle, session rolls up to unseen Done from b1.
        store.markSeen(sessionID: "s1", blockID: "b2", outcomeAt: t1, now: t2)
        let midRows = SSHTerminalRexListRow.rows(hostName: "studio", state: .init(snapshot: snapshot), seenAt: seenAt)
        let midSession = midRows.compactMap { if case .session(let s) = $0.kind { s } else { nil } }.first
        let midPanes = midRows.compactMap { if case .pane(let p) = $0.kind { p } else { nil } }
        #expect(midSession?.status == .known(.done))
        #expect(midPanes.map(\.status) == [.known(.done), .known(.idle)])

        // Panel shows the same per-pane seen state in Panes and Sessions sections.
        let panelState = RexSessionState(
            panes: [
                .init(blockID: "b1", name: "agy", records: [record(.done, updatedAt: t1)]),
                .init(blockID: "b2", name: "claude", records: [record(.error, updatedAt: t1)]),
            ],
            shown: "b2",
            minimap: []
        )
        let sections = SSHTerminalRexPanelContent.sections(
            settings: .init(), sessionID: "s1", state: panelState,
            snapshot: snapshot, statusRows: [], seenAt: seenAt
        )
        let panesSection = try #require(sections.first { $0.id == "panes" })
        if case .item(_, _, let b1Status) = panesSection.rows[1].kind {
            #expect(b1Status == .known(.done))
        } else {
            Issue.record("expected pane row for b1")
        }
        if case .item(_, _, let b2Status) = panesSection.rows[2].kind {
            #expect(b2Status == .known(.idle))
        } else {
            Issue.record("expected pane row for b2")
        }

        // View b1 too: both panes and session settle to Idle.
        store.markSeen(sessionID: "s1", blockID: "b1", outcomeAt: t1, now: t2)
        let afterRows = SSHTerminalRexListRow.rows(hostName: "studio", state: .init(snapshot: snapshot), seenAt: seenAt)
        let afterSession = afterRows.compactMap { if case .session(let s) = $0.kind { s } else { nil } }.first
        let afterPanes = afterRows.compactMap { if case .pane(let p) = $0.kind { p } else { nil } }
        #expect(afterSession?.status == .known(.idle))
        #expect(afterPanes.map(\.status) == [.known(.idle), .known(.idle)])
    }

    @Test func seenStatePersistsAcrossRelaunchAndPrunesExpiredEntries() throws {
        let suite = "RexPaneSeenTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let old = Date(timeIntervalSince1970: 1_000)
        let recent = old.addingTimeInterval(RexPaneSeenStore.retention + 100)

        let first = RexPaneSeenStore(defaults: defaults, storageKey: "test.seen")
        first.markSeen(sessionID: "s1", blockID: "old", now: old)
        first.markSeen(sessionID: "s1", blockID: "recent", now: recent)

        let relaunched = RexPaneSeenStore(defaults: defaults, storageKey: "test.seen")
        #expect(relaunched.seenAt(sessionID: "s1", blockID: "old") == nil, "expired entries are pruned")
        #expect(relaunched.seenAt(sessionID: "s1", blockID: "recent") == recent)
        #expect(relaunched.seenAt(sessionID: "s1", blockID: "never-seen") == nil)
    }

    @Test func recordWithoutTimestampIsUnseenBeforeViewAndIdleAfterView() {
        let bareDone = SSHTerminalPaneRecord(id: "", state: .done, app: "agy", updatedAt: nil)
        #expect(SSHTerminalPaneRecord.headline(of: [bareDone], seenAt: nil) == .done)
        #expect(SSHTerminalPaneRecord.headline(of: [bareDone], seenAt: Date(timeIntervalSince1970: 100)) == .idle)
    }

    @Test func rexSessionsContentUsesPerPaneSeenState() async throws {
        let world = RexFakeWorld(sessions: [
            .init(id: "s1", label: "work", serverLabel: "work", windows: [
                .init(id: "w0", label: "Window 1", focused: "b1", panes: [
                    .init(
                        block: "b1",
                        title: "agy",
                        records: #"[{"id":"","state":"done","app":"agy","updated_at":"2026-12-02T17:00:00.000Z"}]"#
                    ),
                    .init(
                        block: "b2",
                        title: "claude",
                        records: #"[{"id":"","state":"error","app":"claude","updated_at":"2026-12-02T17:00:00.000Z"}]"#
                    ),
                ]),
            ]),
        ])
        let monitor = RexMonitor(publishDelay: .milliseconds(20), retryDelay: { _, _ in .seconds(30) })
        let host = RexPreviewStreamHost(world: world)
        let task = Task { await monitor.run(over: host) }
        defer { task.cancel() }
        try #require(await waitForMainActorCondition(timeout: .seconds(5)) { monitor.snapshot != nil })

        let store = RexPaneSeenStore(defaults: nil)
        let seenAt: (String, String) -> Date? = { store.seenAt(sessionID: $0, blockID: $1) }

        func statuses() -> [SSHTerminalOverviewRow.Status] {
            SSHTerminalRexSessionsContent.rexSections(monitor, seenAt: seenAt)
                .flatMap(\.rows)
                .compactMap { if case .item(_, _, let status) = $0.kind { status } else { nil } }
        }

        #expect(statuses() == [.known(.done), .known(.error)])

        let viewed = try Date("2026-12-02T17:05:00.000Z", strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        store.markSeen(sessionID: "s1", blockID: "b1", now: viewed)
        #expect(statuses() == [.known(.idle), .known(.error)])
    }

    @Test func viewerDeinitClearsViewingSlotSoLaterFinishShowsUnseen() {
        let store = RexPaneSeenStore(defaults: nil)
        let t1 = Date(timeIntervalSince1970: 1_000)
        var viewer: RexPaneSeenViewer? = RexPaneSeenViewer(store: store)
        if let viewer {
            store.setViewing(sessionID: "s1", blockID: "b1", viewer: viewer.id, outcomeAt: t1, now: t1)
        }
        #expect(store.seenAt(sessionID: "s1", blockID: "b1") == .distantFuture)

        viewer = nil
        #expect(store.seenAt(sessionID: "s1", blockID: "b1") != .distantFuture)
        let futureFinish = Date().addingTimeInterval(60)
        let finished = pane("b1", [record(.done, updatedAt: futureFinish)])
        #expect(finished.status(seenAt: store.seenAt(sessionID: "s1", blockID: "b1")) == .done)
    }
}
