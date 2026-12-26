import Testing
import Foundation
@testable import Oppi

@Suite("ServerConnection")
@MainActor
struct ServerConnectionTests {

    // MARK: - Message routing (via TestEventPipeline)

    @Test func routeExtensionSetStatusStoresSurfaceState() async {
        let (conn, pipe) = await makeTestConnection()

        pipe.handle(
            .extensionUINotification(
                ExtensionUINotification(
                    method: "setStatus",
                    message: nil,
                    notifyType: nil,
                    statusKey: "review",
                    statusText: "running",
                    title: nil,
                    text: nil,
                    widgetKey: nil,
                    widgetLines: nil,
                    widgetPlacement: nil
                )
            ),
            sessionId: "s1"
        )

        #expect(conn.extensionSurfaces.state(for: "s1")?.statuses["review"]?.text == "running")
    }

    @Test func routeExtensionSetStatusClearsEmptyText() async {
        let (conn, pipe) = await makeTestConnection()

        pipe.handle(
            .extensionUINotification(
                ExtensionUINotification(
                    method: "setStatus",
                    message: nil,
                    notifyType: nil,
                    statusKey: "working-words",
                    statusText: "shuffled · 18 phrases",
                    title: nil,
                    text: nil,
                    widgetKey: nil,
                    widgetLines: nil,
                    widgetPlacement: nil
                )
            ),
            sessionId: "s1"
        )
        pipe.handle(
            .extensionUINotification(
                ExtensionUINotification(
                    method: "setStatus",
                    message: nil,
                    notifyType: nil,
                    statusKey: "working-words",
                    statusText: " ",
                    title: nil,
                    text: nil,
                    widgetKey: nil,
                    widgetLines: nil,
                    widgetPlacement: nil
                )
            ),
            sessionId: "s1"
        )

        #expect(conn.extensionSurfaces.state(for: "s1")?.statuses["working-words"] == nil)
    }

    @Test func routeExtensionWorkingNotificationsStoreTimelineState() async {
        let (conn, pipe) = await makeTestConnection()

        pipe.handle(
            .extensionUINotification(
                ExtensionUINotification(
                    method: "setWorkingMessage",
                    message: "Running checks",
                    notifyType: nil,
                    statusKey: nil,
                    statusText: nil,
                    title: nil,
                    text: nil,
                    widgetKey: nil,
                    widgetLines: nil,
                    widgetPlacement: nil
                )
            ),
            sessionId: "s1"
        )
        pipe.handle(
            .extensionUINotification(
                ExtensionUINotification(
                    method: "setWorkingVisible",
                    message: nil,
                    notifyType: nil,
                    statusKey: nil,
                    statusText: nil,
                    title: nil,
                    text: nil,
                    widgetKey: nil,
                    widgetLines: nil,
                    widgetPlacement: nil,
                    workingVisible: false
                )
            ),
            sessionId: "s1"
        )
        pipe.handle(
            .extensionUINotification(
                ExtensionUINotification(
                    method: "setWorkingIndicator",
                    message: nil,
                    notifyType: nil,
                    statusKey: nil,
                    statusText: nil,
                    title: nil,
                    text: nil,
                    widgetKey: nil,
                    widgetLines: nil,
                    widgetPlacement: nil,
                    workingIndicator: ExtensionUIWorkingIndicator(frames: ["●"], intervalMs: 250)
                )
            ),
            sessionId: "s1"
        )

        let working = conn.extensionSurfaces.state(for: "s1")?.working
        #expect(working?.message == "Running checks")
        #expect(working?.visible == false)
        #expect(working?.indicator?.frames == ["●"])
        #expect(working?.indicator?.intervalMs == 250)
    }

    /// The chat screen reads `layout`; an elapsed-time tick must not rerun it.
    @Test func workingTextTickLeavesTheChatLayoutUntouched() async {
        let (conn, pipe) = await makeTestConnection()
        let surface = conn.extensionSurfaces.surface(for: "s1")
        func notification(_ method: String, message: String? = nil, statusText: String? = nil) -> ServerMessage {
            .extensionUINotification(ExtensionUINotification(
                method: method,
                message: message,
                notifyType: nil,
                statusKey: statusText == nil ? nil : "review",
                statusText: statusText,
                title: nil,
                text: nil,
                widgetKey: nil,
                widgetLines: nil,
                widgetPlacement: nil
            ))
        }
        func layoutChanges(_ message: ServerMessage) -> Bool {
            // onChange runs synchronously inside the mutating handle call.
            nonisolated(unsafe) var changed = false
            withObservationTracking { _ = surface.layout } onChange: { changed = true }
            pipe.handle(message, sessionId: "s1")
            return changed
        }

        #expect(layoutChanges(notification("setWorkingMessage", message: "Busy \u{00B7} 1s")) == false)
        #expect(layoutChanges(notification("setWorkingMessage", message: "Busy \u{00B7} 2s")) == false)
        #expect(surface.workingMessage == "Busy \u{00B7} 2s")
        #expect(surface.state.working?.message == "Busy \u{00B7} 2s")
        #expect(layoutChanges(notification("setStatus", statusText: "running")) == true)
    }

    @Test func routeExtensionHiddenThinkingLabelStoresAndClearsTimelineState() async {
        let (conn, pipe) = await makeTestConnection()

        pipe.handle(
            .extensionUINotification(
                ExtensionUINotification(
                    method: "setHiddenThinkingLabel",
                    message: nil,
                    notifyType: nil,
                    statusKey: nil,
                    statusText: nil,
                    title: nil,
                    text: nil,
                    widgetKey: nil,
                    widgetLines: nil,
                    widgetPlacement: nil,
                    hiddenThinkingLabel: " Private reasoning "
                )
            ),
            sessionId: "s1"
        )

        #expect(conn.extensionSurfaces.state(for: "s1")?.hiddenThinkingLabel == "Private reasoning")

        pipe.handle(
            .extensionUINotification(
                ExtensionUINotification(
                    method: "setHiddenThinkingLabel",
                    message: nil,
                    notifyType: nil,
                    statusKey: nil,
                    statusText: nil,
                    title: nil,
                    text: nil,
                    widgetKey: nil,
                    widgetLines: nil,
                    widgetPlacement: nil
                )
            ),
            sessionId: "s1"
        )

        #expect(conn.extensionSurfaces.state(for: "s1") == nil)
    }

    @Test func routeExtensionToolsExpandedStoresTimelineState() async {
        let (conn, pipe) = await makeTestConnection()

        pipe.handle(
            .extensionUINotification(
                ExtensionUINotification(
                    method: "setToolsExpanded",
                    message: nil,
                    notifyType: nil,
                    statusKey: nil,
                    statusText: nil,
                    title: nil,
                    text: nil,
                    widgetKey: nil,
                    widgetLines: nil,
                    widgetPlacement: nil,
                    toolsExpanded: true
                )
            ),
            sessionId: "s1"
        )

        #expect(conn.extensionSurfaces.state(for: "s1")?.toolsExpanded == true)

        pipe.handle(
            .extensionUINotification(
                ExtensionUINotification(
                    method: "setToolsExpanded",
                    message: nil,
                    notifyType: nil,
                    statusKey: nil,
                    statusText: nil,
                    title: nil,
                    text: nil,
                    widgetKey: nil,
                    widgetLines: nil,
                    widgetPlacement: nil,
                    toolsExpanded: false
                )
            ),
            sessionId: "s1"
        )

        #expect(conn.extensionSurfaces.state(for: "s1")?.toolsExpanded == false)
    }

    @Test func routeExtensionNativeWidgetStoresPlacement() async {
        let (conn, pipe) = await makeTestConnection()
        let nativeSurface = ExtensionUINativeSurface(
            version: 1,
            id: "widget:below",
            source: "widget",
            presentation: ExtensionUINativePresentation(
                style: "surfacePanel",
                title: "Below editor",
                subtitle: nil
            ),
            blocks: [
                .text(
                    base: ExtensionUIBlockBase(id: "body", accessibility: nil),
                    spans: [
                        ExtensionUITextSpan(
                            text: "Rendered below the composer",
                            role: nil,
                            traits: nil,
                            link: nil
                        ),
                    ]
                ),
            ],
            fallback: nil
        )

        pipe.handle(
            .extensionUINotification(
                ExtensionUINotification(
                    method: "setWidget",
                    message: nil,
                    notifyType: nil,
                    statusKey: nil,
                    statusText: nil,
                    title: nil,
                    text: nil,
                    widgetKey: "below",
                    widgetLines: ["Rendered below the composer"],
                    widgetPlacement: "belowEditor",
                    nativeSurface: nativeSurface
                )
            ),
            sessionId: "s1"
        )

        let stored = conn.extensionSurfaces.state(for: "s1")?.nativeSurfaces["widget:below"]
        #expect(stored?.surface.id == "widget:below")
        #expect(stored?.placement == "belowEditor")
        #expect(conn.extensionSurfaces.state(for: "s1")?.widgets["below"] == nil)
    }

    @Test func routeMixedNativeAndTextWidgetsPreservesPiTUIOrder() async throws {
        let (conn, pipe) = await makeTestConnection()
        let nativeSurface = ExtensionUINativeSurface(
            version: 1,
            id: "widget:jobs",
            source: "widget",
            presentation: ExtensionUINativePresentation(
                style: "surfacePanel",
                title: "Agents",
                subtitle: nil
            ),
            blocks: [
                .text(
                    base: ExtensionUIBlockBase(id: "agents-body", accessibility: nil),
                    spans: [ExtensionUITextSpan(text: "Agents active", role: nil, traits: nil, link: nil)]
                ),
            ],
            fallback: nil
        )

        pipe.handle(
            .extensionUINotification(
                ExtensionUINotification(
                    method: "setWidget",
                    message: nil,
                    notifyType: nil,
                    statusKey: nil,
                    statusText: nil,
                    title: nil,
                    text: nil,
                    widgetKey: "jobs",
                    widgetLines: ["Agents active"],
                    widgetPlacement: nil,
                    nativeSurface: nativeSurface
                )
            ),
            sessionId: "s1"
        )
        pipe.handle(
            .extensionUINotification(
                ExtensionUINotification(
                    method: "setWidget",
                    message: nil,
                    notifyType: nil,
                    statusKey: nil,
                    statusText: nil,
                    title: nil,
                    text: nil,
                    widgetKey: "goal",
                    widgetLines: ["Goal active"],
                    widgetPlacement: nil
                )
            ),
            sessionId: "s1"
        )

        let surface = try #require(conn.extensionSurfaces.state(for: "s1"))
        #expect(surface.nativeSurfaces["widget:jobs"]?.key == "jobs")
        #expect(surface.nativeSurfaces["widget:jobs"]?.order == 1)
        #expect(surface.widgets["goal"]?.order == 2)
        #expect(surface.widgetEntries(in: .aboveEditor).map(\.id) == ["native:jobs", "widget:goal"])
    }

    @Test func routeReplacingWidgetMovesItToLatestPiTUIPosition() async throws {
        let (conn, pipe) = await makeTestConnection()
        let nativeSurface = ExtensionUINativeSurface(
            version: 1,
            id: "widget:jobs",
            source: "widget",
            presentation: ExtensionUINativePresentation(
                style: "surfacePanel",
                title: "Agents",
                subtitle: nil
            ),
            blocks: [
                .text(
                    base: ExtensionUIBlockBase(id: "agents-body", accessibility: nil),
                    spans: [ExtensionUITextSpan(text: "Agents active", role: nil, traits: nil, link: nil)]
                ),
            ],
            fallback: nil
        )

        for notification in [
            ExtensionUINotification(
                method: "setWidget",
                message: nil,
                notifyType: nil,
                statusKey: nil,
                statusText: nil,
                title: nil,
                text: nil,
                widgetKey: "jobs",
                widgetLines: ["Agents active"],
                widgetPlacement: nil,
                nativeSurface: nativeSurface
            ),
            ExtensionUINotification(
                method: "setWidget",
                message: nil,
                notifyType: nil,
                statusKey: nil,
                statusText: nil,
                title: nil,
                text: nil,
                widgetKey: "goal",
                widgetLines: ["Goal active"],
                widgetPlacement: nil
            ),
            ExtensionUINotification(
                method: "setWidget",
                message: nil,
                notifyType: nil,
                statusKey: nil,
                statusText: nil,
                title: nil,
                text: nil,
                widgetKey: "jobs",
                widgetLines: ["Agents updated"],
                widgetPlacement: nil,
                nativeSurface: nativeSurface
            ),
        ] {
            pipe.handle(.extensionUINotification(notification), sessionId: "s1")
        }

        let surface = try #require(conn.extensionSurfaces.state(for: "s1"))
        #expect(surface.nativeSurfaces["widget:jobs"]?.order == 3)
        #expect(surface.widgets["goal"]?.order == 2)
        #expect(surface.widgetEntries(in: .aboveEditor).map(\.id) == ["widget:goal", "native:jobs"])
    }

    @Test func routeStatusDoesNotBecomeWidgetEntry() async throws {
        let (conn, pipe) = await makeTestConnection()

        pipe.handle(
            .extensionUINotification(
                ExtensionUINotification(
                    method: "setStatus",
                    message: nil,
                    notifyType: nil,
                    statusKey: "jobs",
                    statusText: "1 running agent",
                    title: nil,
                    text: nil,
                    widgetKey: nil,
                    widgetLines: nil,
                    widgetPlacement: nil
                )
            ),
            sessionId: "s1"
        )
        pipe.handle(
            .extensionUINotification(
                ExtensionUINotification(
                    method: "setWidget",
                    message: nil,
                    notifyType: nil,
                    statusKey: nil,
                    statusText: nil,
                    title: nil,
                    text: nil,
                    widgetKey: "goal",
                    widgetLines: ["Goal active"],
                    widgetPlacement: nil
                )
            ),
            sessionId: "s1"
        )

        let surface = try #require(conn.extensionSurfaces.state(for: "s1"))
        #expect(surface.hasVisibleMetadata(in: .aboveEditor))
        #expect(surface.widgetEntries(in: .aboveEditor).map(\.id) == ["widget:goal"])
    }

    @Test func statusWithSameRawKeyAttachesToScopedNativeSurface() throws {
        let surface = ExtensionSurfaceState(
            statuses: [
                "goal": ExtensionStatusState(
                    key: "goal",
                    text: "goal: Active 1/25"
                ),
            ],
            nativeSurfaces: [
                "widget:goal": ExtensionNativeSurfaceState(
                    key: "goal",
                    surface: ExtensionUINativeSurface(
                        version: 1,
                        id: "widget:goal",
                        source: "widget",
                        presentation: ExtensionUINativePresentation(
                            style: "surfacePanel",
                            title: "Goal",
                            subtitle: nil
                        ),
                        blocks: [
                            .activityList(
                                base: ExtensionUIBlockBase(id: "goal-status", accessibility: nil),
                                rows: [
                                    ExtensionUIActivityRow(
                                        id: "goal-1",
                                        title: "Keep working",
                                        subtitle: "Active",
                                        detail: nil,
                                        state: "running",
                                        progress: nil,
                                        link: nil,
                                        children: nil
                                    ),
                                ]
                            ),
                        ],
                        fallback: nil
                    ),
                    placement: "aboveEditor",
                    extensionScopeId: "repo:goal",
                    extensionDisplayName: "Goal"
                ),
            ]
        )

        #expect(surface.standaloneStatusEntries().isEmpty)
        #expect(
            surface.attachedStatusText(
                for: "goal",
                extensionScopeId: "repo:goal"
            ) == "goal: Active 1/25"
        )
    }

    @Test func scopedSingletonStatusStillAttachesWhenKeysDiffer() {
        let surface = ExtensionSurfaceState(
            statuses: [
                "subagents": ExtensionStatusState(
                    key: "subagents",
                    text: "1 running agent",
                    extensionScopeId: "repo:subagents",
                    extensionDisplayName: "Subagents"
                ),
            ],
            widgets: [
                "agents": ExtensionWidgetState(
                    key: "agents",
                    lines: ["Agents active"],
                    placement: "aboveEditor",
                    extensionScopeId: "repo:subagents",
                    extensionDisplayName: "Subagents"
                ),
            ]
        )

        #expect(surface.standaloneStatusEntries().isEmpty)
        #expect(
            surface.attachedStatusText(
                for: "agents",
                extensionScopeId: "repo:subagents"
            ) == "1 running agent"
        )
    }

    @Test func standaloneStatusEntriesCollapseVisibleDuplicates() throws {
        let surface = ExtensionSurfaceState(
            statuses: [
                "first": ExtensionStatusState(
                    key: "oppi-dev",
                    text: "running Oppi install"
                ),
                "second": ExtensionStatusState(
                    key: "oppi-dev ",
                    text: "running Oppi install"
                ),
            ]
        )

        let entries = surface.standaloneStatusEntries()
        let entry = try #require(entries.first)
        #expect(entries.count == 1)
        #expect(entry.key == "oppi-dev")
        #expect(entry.text == "running Oppi install")
    }

    @Test func routeDefocusedTerminalStateKeepsFocusedExtensionSurface() async {
        let (conn, pipe) = await makeTestConnection(sessionId: "focused")
        conn.extensionSurfaces.surface(for: "focused").replace(with: ExtensionSurfaceState(
            widgets: [
                "goal": ExtensionWidgetState(
                    key: "goal",
                    lines: ["Goal: Pursuing goal"],
                    placement: "aboveEditor"
                )
            ]
        ))
        let other = makeTestSession(id: "other", status: .stopped)

        pipe.handle(.state(session: other), sessionId: "focused")

        #expect(conn.extensionSurfaces.state(for: "focused")?.widgets["goal"]?.lines == ["Goal: Pursuing goal"])
    }

    @Test func routeReadyStateKeepsPersistentExtensionSurface() async {
        let (conn, pipe) = await makeTestConnection(sessionId: "s1")
        conn.extensionSurfaces.surface(for: "s1").replace(with: ExtensionSurfaceState(
            widgets: [
                "goal": ExtensionWidgetState(
                    key: "goal",
                    lines: ["Goal: Pursuing goal"],
                    placement: "aboveEditor"
                )
            ]
        ))

        pipe.handle(.state(session: makeTestSession(id: "s1", status: .ready)), sessionId: "s1")

        #expect(conn.extensionSurfaces.state(for: "s1")?.widgets["goal"]?.lines == ["Goal: Pursuing goal"])
    }

    @Test func routeExtensionStatusWithAnyKeyStoresChatSurfaceEntry() async {
        let (conn, pipe) = await makeTestConnection()

        pipe.handle(
            .extensionUINotification(
                ExtensionUINotification(
                    method: "setStatus",
                    message: nil,
                    notifyType: nil,
                    statusKey: "extension-status",
                    statusText: "live",
                    title: nil,
                    text: nil,
                    widgetKey: nil,
                    widgetLines: nil,
                    widgetPlacement: nil
                )
            ),
            sessionId: "s1"
        )

        #expect(conn.extensionSurfaces.state(for: "s1")?.statuses["extension-status"]?.text == "live")
    }

    @Test func routeExtensionStatusWithAnyKeyUpdatesExistingChatSurfaceEntry() async {
        let (conn, pipe) = await makeTestConnection()
        conn.extensionSurfaces.surface(for: "s1").replace(with: ExtensionSurfaceState(
            statuses: [
                "extension-status": ExtensionStatusState(key: "extension-status", text: "live"),
            ]
        ))

        pipe.handle(
            .extensionUINotification(
                ExtensionUINotification(
                    method: "setStatus",
                    message: nil,
                    notifyType: nil,
                    statusKey: "extension-status",
                    statusText: "updated",
                    title: nil,
                    text: nil,
                    widgetKey: nil,
                    widgetLines: nil,
                    widgetPlacement: nil
                )
            ),
            sessionId: "s1"
        )

        #expect(conn.extensionSurfaces.state(for: "s1")?.statuses["extension-status"]?.text == "updated")
    }

    @Test func routeExtensionSetEditorTextUpdatesComposerState() async {
        let (conn, pipe) = await makeTestConnection()

        pipe.handle(
            .extensionUINotification(
                ExtensionUINotification(
                    method: "set_editor_text",
                    message: nil,
                    notifyType: nil,
                    statusKey: nil,
                    statusText: nil,
                    title: nil,
                    text: "Act on the review findings",
                    widgetKey: nil,
                    widgetLines: nil,
                    widgetPlacement: nil
                )
            ),
            sessionId: "s1"
        )

        #expect(conn.chatState.extensionEditorTextUpdate?.sessionId == "s1")
        #expect(conn.chatState.extensionEditorTextUpdate?.text == "Act on the review findings")
    }

    @Test func currentServerIdNilByDefault() {
        let conn = ServerConnection()
        #expect(conn.currentServerId == nil)
    }
}

// MARK: - Workspace summary

@Suite("Workspace Summary Sync")
@MainActor
struct WorkspaceSummarySyncTests {
    @Test func syncWorkspaceSummaryFallsBackToLocalProjectionWhenNoStoredSnapshot() async {
        let conn = await makeLegacyForegroundRecoveryConnection()

        let rootBusy = makeTestSession(
            id: "root-busy",
            workspaceId: "w1",
            status: .busy,
            lastActivity: Date(timeIntervalSince1970: 1_700_000_100)
        )
        let rootStopped = makeTestSession(
            id: "root-stopped",
            workspaceId: "w1",
            status: .stopped,
            lastActivity: Date(timeIntervalSince1970: 1_700_000_200)
        )
        let errorSession = makeTestSession(
            id: "error-session",
            workspaceId: "w1",
            status: .error,
            lastActivity: Date(timeIntervalSince1970: 1_700_000_300)
        )

        conn.sessionStore.applyServerSnapshot([rootBusy, rootStopped, errorSession])
        conn.syncWorkspaceSummary(workspaceId: "w1")

        let summary = conn.workspaceStore.workspaceSummaries["w1"]
        #expect(summary?.activeCount == 2)
        #expect(summary?.stoppedCount == 1)
        #expect(summary?.hasAttention == true)
        #expect(summary?.hasErrorRoot == true)
        #expect(summary?.latestActivity == errorSession.lastActivity)
    }

    @Test func syncWorkspaceSummaryPreservesStoredCountsAndUsesLiveAttentionOverlay() async {
        let conn = await makeLegacyForegroundRecoveryConnection()

        conn.workspaceStore.setStoredWorkspaceSummariesForTesting([
            "w1": WorkspaceListSummary(
                workspaceId: "w1",
                activeCount: 4,
                stoppedCount: 12,
                hasAttention: true,
                hasErrorRoot: false,
                latestActivity: Date(timeIntervalSince1970: 1_700_000_000)
            )
        ])
        conn.sessionStore.applyServerSnapshot([
            makeTestSession(
                id: "ready-root",
                workspaceId: "w1",
                status: .ready,
                lastActivity: Date(timeIntervalSince1970: 1_700_000_500)
            )
        ])

        conn.syncWorkspaceSummary(workspaceId: "w1")

        let idleSummary = conn.workspaceStore.workspaceSummaries["w1"]
        #expect(idleSummary?.activeCount == 4)
        #expect(idleSummary?.stoppedCount == 12)
        #expect(idleSummary?.hasAttention == false)
        #expect(idleSummary?.hasErrorRoot == false)
        #expect(idleSummary?.latestActivity == Date(timeIntervalSince1970: 1_700_000_500))

    }

    @Test func syncWorkspaceSummaryUsesPendingExtensionDialogAttention() async {
        let conn = await makeLegacyForegroundRecoveryConnection()
        let session = makeTestSession(id: "ready-root", workspaceId: "w1", status: .ready)
        conn.sessionStore.applyServerSnapshot([session])

        conn.syncWorkspaceSummary(workspaceId: "w1")
        #expect(conn.workspaceStore.workspaceSummaries["w1"]?.hasAttention == false)

        conn.storeExtensionDialog(
            ExtensionUIRequest(
                id: "ui-1",
                sessionId: "ready-root",
                method: "editor",
                title: "Dangerous command",
                prefill: "Review this change before continuing."
            ),
            for: "ready-root",
            isFocusedSession: false
        )
        #expect(conn.extensionDialogs.hasPending(for: "ready-root") == true)
        #expect(conn.workspaceStore.workspaceSummaries["w1"]?.hasAttention == true)

        conn.clearExtensionDialog(id: "ui-1")
        #expect(conn.extensionDialogs.hasPending(for: "ready-root") == false)
        #expect(conn.workspaceStore.workspaceSummaries["w1"]?.hasAttention == false)
    }

    @Test func syncWorkspaceSummaryUsesListProjectionAttentionCounts() async {
        let conn = await makeLegacyForegroundRecoveryConnection()
        var summary = SessionSummary(from: makeTestSession(id: "ready-root", workspaceId: "w1", status: .ready))
        summary.pendingAskCount = 1

        conn.sessionStore.upsertManySummaries([summary])
        conn.syncWorkspaceSummary(workspaceId: "w1")
        #expect(conn.workspaceStore.workspaceSummaries["w1"]?.hasAttention == true)

        summary.pendingAskCount = 0
        conn.sessionStore.upsertManySummaries([summary])
        conn.syncWorkspaceSummary(workspaceId: "w1")
        #expect(conn.workspaceStore.workspaceSummaries["w1"]?.hasAttention == false)
    }

    @Test func syncWorkspaceSummaryClearsLocalErrorOverlayOnceLiveStateRecovers() async {
        let conn = await makeLegacyForegroundRecoveryConnection()

        conn.workspaceStore.setStoredWorkspaceSummariesForTesting([
            "w1": WorkspaceListSummary(
                workspaceId: "w1",
                activeCount: 2,
                stoppedCount: 8,
                hasAttention: false,
                hasErrorRoot: false,
                latestActivity: Date(timeIntervalSince1970: 1_700_000_000)
            )
        ])

        let rootError = makeTestSession(id: "root", workspaceId: "w1", status: .error)
        conn.sessionStore.applyServerSnapshot([rootError])
        conn.syncWorkspaceSummary(workspaceId: "w1")
        #expect(conn.workspaceStore.workspaceSummaries["w1"]?.hasErrorRoot == true)
        #expect(conn.workspaceStore.workspaceSummaries["w1"]?.hasAttention == true)

        let recoveredRoot = makeTestSession(id: "root", workspaceId: "w1", status: .ready)
        conn.sessionStore.applyServerSnapshot([recoveredRoot])
        conn.syncWorkspaceSummary(workspaceId: "w1")
        #expect(conn.workspaceStore.workspaceSummaries["w1"]?.hasErrorRoot == false)
        #expect(conn.workspaceStore.workspaceSummaries["w1"]?.hasAttention == false)
    }

    @Test func syncAllWorkspaceSummariesRemovesFallbackOnlyWorkspaceWhenLocalStateDisappears() async {
        let conn = await makeLegacyForegroundRecoveryConnection()

        conn.sessionStore.applyServerSnapshot([
            makeTestSession(id: "root", workspaceId: "w1", status: .ready)
        ])
        conn.syncAllWorkspaceSummariesFromLocalState()
        #expect(conn.workspaceStore.workspaceSummaries["w1"]?.activeCount == 1)

        conn.sessionStore.remove(id: "root")
        conn.syncAllWorkspaceSummariesFromLocalState()
        #expect(conn.workspaceStore.workspaceSummaries["w1"] == nil)
    }

    // MARK: - Workspace summary attention sync

    @Test func workspaceAttentionSnapshotClearsStaleWorkspaceBadge() async {
        let (conn, _) = await makeTestConnection()
        conn.sessionStore.upsert(makeTestSession(id: "s1", workspaceId: "w1"))
        conn.workspaceStore.setStoredWorkspaceSummariesForTesting([
            "w1": WorkspaceListSummary(
                workspaceId: "w1",
                activeCount: 1,
                stoppedCount: 12,
                hasAttention: true,
                hasErrorRoot: false
            )
        ])
        conn.storeAskRequest(
            AskRequest(id: "a1", sessionId: "s1", questions: [], allowCustom: true, timeout: nil, workspaceId: "w1"),
            for: "s1",
            isFocusedSession: true
        )

        conn.applyWorkspaceAttentionSnapshot(
            APIClient.WorkspaceAttentionResponse(
                workspaceId: "w1",
                serverNow: 0,
                attention: .init(asks: [])
            )
        )

        #expect(conn.askRequestStore.pending.isEmpty)
        #expect(conn.workspaceStore.workspaceSummaries["w1"]?.hasAttention == false)
        #expect(conn.workspaceStore.workspaceSummaries["w1"]?.hasErrorRoot == false)
    }

    @Test func workspaceAttentionSnapshotPreservesRootErrorAttention() async {
        let (conn, _) = await makeTestConnection()
        conn.sessionStore.upsert(makeTestSession(id: "s1", workspaceId: "w1"))
        conn.workspaceStore.setStoredWorkspaceSummariesForTesting([
            "w1": WorkspaceListSummary(
                workspaceId: "w1",
                activeCount: 1,
                stoppedCount: 12,
                hasAttention: true,
                hasErrorRoot: true
            )
        ])
        conn.storeAskRequest(
            AskRequest(id: "a1", sessionId: "s1", questions: [], allowCustom: true, timeout: nil, workspaceId: "w1"),
            for: "s1",
            isFocusedSession: true
        )

        conn.applyWorkspaceAttentionSnapshot(
            APIClient.WorkspaceAttentionResponse(
                workspaceId: "w1",
                serverNow: 0,
                attention: .init(asks: [])
            )
        )

        #expect(conn.workspaceStore.workspaceSummaries["w1"]?.hasAttention == true)
        #expect(conn.workspaceStore.workspaceSummaries["w1"]?.hasErrorRoot == true)
    }

    @Test func askLifecycleSyncsWorkspaceSummaryAttention() async {
        let (conn, _) = await makeTestConnection()
        conn.sessionStore.upsert(makeTestSession(id: "s1", workspaceId: "w1"))
        conn.workspaceStore.setStoredWorkspaceSummariesForTesting([
            "w1": WorkspaceListSummary(
                workspaceId: "w1",
                activeCount: 1,
                stoppedCount: 0,
                hasAttention: false,
                hasErrorRoot: false
            )
        ])
        let ask = AskRequest(
            id: "a1",
            sessionId: "s1",
            questions: [],
            allowCustom: true,
            timeout: nil,
            workspaceId: "w1"
        )

        conn.storeAskRequest(ask, for: "s1", isFocusedSession: true)
        #expect(conn.workspaceStore.workspaceSummaries["w1"]?.hasAttention == true)

        conn.clearAskState(for: "s1")
        #expect(conn.workspaceStore.workspaceSummaries["w1"]?.hasAttention == false)
    }
}

@MainActor
private func makeLegacyForegroundRecoveryConnection() async -> ServerConnection {
    let conn = ServerConnection()
    await configureTestConnection(conn, credentials: ServerCredentials(
        host: "test.local", port: 7749, token: "sk_test", name: "Test",
        serverFingerprint: "sha256:legacy-foreground-recovery"
    ))
    conn.setAPIClientForTesting(makeLegacyForegroundRecoveryFailingAPIClient())
    return conn
}

private func makeLegacyForegroundRecoveryFailingAPIClient() -> APIClient {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [LegacyForegroundRecoveryFailingURLProtocol.self]
    config.timeoutIntervalForRequest = 0.1
    config.timeoutIntervalForResource = 0.1
    config.waitsForConnectivity = false
    return APIClient(
        baseURL: URL(string: "http://test.local:7749")!,
        token: "sk_test",
        configuration: config
    )
}

private final class LegacyForegroundRecoveryFailingURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
    }

    override func stopLoading() {}
}
