#if DEBUG
import UIKit

// MARK: - Code Mode Calls Preview

/// `SCREENSHOT_SCREEN=codemode-calls`: two code mode scripts in the chat
/// timeline, through the real reducer, as a durable session shows them once
/// almost every tool is a nested call, each with the display (and icon) a
/// server resolves for it. Between them, a top-level read and edit keep the
/// glyphs their facts infer, though the server names the files icon for both.
/// The first script has finished with thirteen calls,
/// three failed and one left unfinished (reads, a web search and fetch, a phone
/// calendar read with no iPhone open, an MCP search, a subagent spawn and wait,
/// a background job start and cancel, a notebook todo with no icon, and a
/// second wait the script ended before). The second is still running: it messaged the subagent,
/// added a todo, read and added calendar events, and has waited on an ask for
/// 2m 12s.
///
/// Around them, the rest of a chat's icons in one place: a compacted-context row and a
/// system row above the turn, a thinking row, a top-level SQL read with its language
/// badge, a call naming an icon the chat has no drawing for (`brain`, the wrench), and
/// the strip above the composer: a running Jobs pill (working mark), a Subagents pill
/// counting up, and a notice chip.
///
/// `SCREENSHOT_CODEMODE_EXPANDED`: `done`, `running`, or `all` expands those
/// rows; any other value leaves both collapsed.
final class CodemodeCallsPreviewController: PreviewRootController {
    init(root: AppRootEnvironment) {
        super.init(
            root: root,
            themeStore: root.themeStore,
            content: PreviewHost.screenStack(root: root) { CodemodeCallsTimelineController(root: root) }
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}

private final class CodemodeCallsTimelineController: UIViewController, NavigationBarHiding {
    private static let sessionID = "preview-codemode-calls"
    private static let doneID = "script-done"
    private static let runningID = "script-running"

    var hidesNavigationBar: Bool { true }

    private let root: AppRootEnvironment
    private let connection = ServerConnection()
    private let reducer = TimelineReducer()
    private let scrollController = ChatScrollController()
    private let timeline = ChatTimelineController()
    private let payloadStore = ChatReaderPayloadStore()
    private let navigation = SceneNavigation()
    private var collectionView: UICollectionView?
    private let strip = ExtensionSurfacePanelView(placement: .aboveEditor, actions: ExtensionSurfaceDrawerActions(openReader: { _ in }))
    private let notice = ExtensionNotifyChipView()

    init(root: AppRootEnvironment) {
        self.root = root
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    isolated deinit {
        if let collectionView {
            timeline.dismantle(collectionView)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .themeBg
        FeatureEducationTips.markToolOutputShortcutUsed()
        FeatureEducationTips.markToolDetailsOpened()
        seed()
        switch ProcessInfo.processInfo.environment["SCREENSHOT_CODEMODE_EXPANDED"] {
        case "done": reducer.expandedItemIDs.insert(Self.doneID)
        case "running": reducer.expandedItemIDs.insert(Self.runningID)
        case "all": reducer.expandedItemIDs.formUnion([Self.doneID, Self.runningID])
        default: break
        }

        timeline.contentRoot = root
        let collectionView = timeline.makeCollectionView(configuration: makeConfiguration(), contentRoot: root)
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        strip.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(strip)
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: strip.topAnchor, constant: -8),
            strip.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            strip.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
        ])
        applyStrip()
        self.collectionView = collectionView
        timeline.update(configuration: makeConfiguration(), collectionView: collectionView)
    }

    // MARK: Fixture

    private func seed() {
        reducer.process(.compactionStart(sessionId: Self.sessionID, reason: "threshold"))
        reducer.process(.compactionEnd(
            sessionId: Self.sessionID, aborted: false, willRetry: false,
            summary: "Earlier: the nested call rows, the phone calendar tools, and the toolcull worker's brief.",
            tokensBefore: 182_400
        ))
        reducer.appendSystemEvent("Model changed to claude-sonnet-5-5")
        _ = reducer.appendUserMessage(
            "Fix the image read match, check the Cloudflare docs, and get a worker on the nested call titles."
        )
        reducer.process(.agentStart(sessionId: Self.sessionID))
        reducer.process(.thinkingDelta(
            sessionId: Self.sessionID,
            delta: "The read match lives in the tool's renderer; check upstream before the worker starts."
        ))
        topLevel("top-sql", tool: "read", path: "server/db/migrations/0042_tool_calls.sql", output: "CREATE TABLE tool_calls (id TEXT PRIMARY KEY);\n")
        startScript(Self.doneID, code: Self.doneCode)
        reducer.toolDetailsStore.setNestedCalls(Self.doneCalls, for: Self.doneID)
        reducer.process(.toolOutput(ToolOutputEventPayload(
            sessionId: Self.sessionID,
            toolEventId: Self.doneID,
            output: "Worker toolcull-app finished: tests pass (job-3 cancelled after).\n1 fetch failed: HTTP 404.",
            isError: false
        )))
        reducer.process(.toolEnd(sessionId: Self.sessionID, toolEventId: Self.doneID, nestedCalls: Self.doneCalls))
        topLevel("top-read", tool: "read", path: "clients/apple/Oppi/Features/Chat/Timeline/Tool/NativeExpandedToolViews.swift", output: "import UIKit\n")
        topLevel("top-edit", tool: "edit", path: "clients/apple/Oppi/Features/Chat/Timeline/Tool/NotebookCellView.swift", output: "Applied 1 edit.")
        startScript(Self.runningID, code: Self.runningCode)
        reducer.toolDetailsStore.setNestedCalls(Self.runningCalls, for: Self.runningID)
    }

    private func startScript(_ id: String, code: String) {
        reducer.process(.toolStart(
            sessionId: Self.sessionID,
            toolEventId: id,
            tool: "codemode",
            args: ["code": .string(code)],
            inputPresentation: .init(fields: ["code": .init(role: "code", language: "javascript")]),
            display: .init(title: "Code mode", icon: "function"),
            outputPresentation: .init(kind: "structured")
        ))
    }

    /// A finished top-level Pi file tool as a server sends it: its renderer's segments, its facts, and the files icon.
    private func topLevel(_ id: String, tool: String, path: String, output: String) {
        let isEdit = tool == "edit"
        reducer.process(.toolStart(
            sessionId: Self.sessionID,
            toolEventId: id,
            tool: tool,
            args: isEdit
                ? ["path": .string(path), "edits": [["oldText": "let row = 0", "newText": "let row = 1"]]]
                : ["path": .string(path)],
            callSegments: [.init(text: "\(tool) ", style: .bold), .init(text: path.split(separator: "/").suffix(2).joined(separator: "/"), style: .accent)],
            inputPresentation: .init(fields: isEdit
                ? ["path": .init(role: "filePath"), "edits": .init(role: "edits")]
                : ["path": .init(role: "filePath")]),
            display: Self.icon("doc.text"),
            outputPresentation: .init(kind: isEdit ? "diffOfEdits" : "fileContent", provenance: "result")
        ))
        reducer.process(.toolOutput(ToolOutputEventPayload(sessionId: Self.sessionID, toolEventId: id, output: output, isError: false)))
        reducer.process(.toolEnd(
            sessionId: Self.sessionID,
            toolEventId: id,
            resultSegments: isEdit ? [.init(text: "applied :12", style: .success)] : nil
        ))
    }

    /// A call's display as a server resolves it: only the icon, so the row names the call by its tool name.
    private static func icon(_ symbol: String) -> ToolDisplay { .init(title: "", icon: symbol) }
    /// A phone tool's display as a server resolves it (`mcp__phone__<tool>`).
    private static func phone(_ title: String, icon: String) -> ToolDisplay { .init(title: title, group: "phone", icon: icon) }

    private static let doneCode = """
    // Read the match, check upstream and Cloudflare, then hand the titles to a worker.
    const [views, upstream] = await Promise.all([
      tools.read({ path: "clients/apple/Oppi/Features/Chat/Timeline/Tool/NativeExpandedToolViews.swift" }),
      tools.read({ path: "packages/coding-agent/src/core/tools/read.ts" }),
    ]);
    const hits = await tools.web_search({ query: "pi coding-agent \\"Read image file\\" path" });
    await tools.web_fetch({ url: hits[0].url }).catch((error) => console.log(error.message));
    await tools.mcp__phone__calendar_events({ start: "2026-12-19", end: "2026-12-20" }).catch((error) => console.log(error.message));
    await tools.subagent__spawn({ name: "toolcull-app", task: brief, model: "anthropic/claude-sonnet-5-5" });
    const job = await tools.background_job__start({ command: testCommand, timeout: 1800 });
    await tools.mcp__cloudflare_api__search({ code: "async () => Object.keys(spec.paths).filter((p) => p.includes('/workers/'))" });
    await tools.subagent__wait({ names: ["toolcull-app"] });
    await tools.background_job__cancel({ job_id: job.jobId });
    await tools.read({ path: "clients/apple/Oppi/Features/Chat/Timeline/Tool/NotebookCellView.swift" });
    await tools.notebook_todo({ text: "Re-capture the call rows" }).catch((error) => console.log(error.message));
    tools.subagent__wait({ names: ["toolcull-app"] });
    await tools.remember({ note: "Nested call titles land after review." });
    """

    private static let doneCalls = NestedToolCalls(calls: [
        .init(id: "d1", name: "read", display: icon("doc.text"), arguments: ["path": "clients/apple/Oppi/Features/Chat/Timeline/Tool/NativeExpandedToolViews.swift"], status: "ok", durationMs: 14),
        .init(id: "d2", name: "read", display: icon("doc.text"), arguments: ["path": "packages/coding-agent/src/core/tools/read.ts"], status: "ok", durationMs: 9),
        // The web tools' icon as their mobile renderer sidecar declares it (`icon: "globe"`).
        .init(id: "d3", name: "web_search", display: icon("globe"), arguments: ["query": "pi coding-agent \"Read image file\" path", "limit": 5], status: "ok", durationMs: 1_840),
        .init(id: "d4", name: "web_fetch", display: icon("globe"), arguments: ["url": "https://github.com/earendil-works/pi/blob/main/packages/coding-agent/src/core/tools/read.ts"], status: "error", durationMs: 3_120, error: "HTTP 404: Not Found"),
        .init(id: "d5", name: "mcp__phone__calendar_events", display: phone("calendar_events", icon: "iphone.slash"), arguments: ["start": "2026-12-19", "end": "2026-12-20"], status: "error", durationMs: 15, error: "No iPhone with phone tools is open. Open Oppi on the iPhone and try again.", details: ["server": "phone", "tool": "calendar_events", "errorCode": "phone_offline"]),
        .init(id: "d6", name: "subagent__spawn", display: icon("person.2"), arguments: ["name": "toolcull-app", "task": "Make nested calls read well in the iOS timeline.\nAdd tests.", "model": "anthropic/claude-sonnet-5-5"], status: "ok", durationMs: 1_420),
        .init(id: "d7", name: "background_job__start", display: icon("gearshape.2"), arguments: ["command": "clients/apple/scripts/sim-pool.sh run -- xcodebuild -project Oppi.xcodeproj -scheme Oppi test -only-testing:OppiTests/ToolCallDocumentTests", "timeout": 1800], status: "ok", durationMs: 88),
        .init(id: "d8", name: "mcp__cloudflare_api__search", display: .init(title: "search", group: "cloudflare_api", icon: "puzzlepiece"), arguments: ["code": "async () => Object.keys(spec.paths).filter((p) => p.includes('/workers/'))"], status: "ok", durationMs: 640),
        .init(id: "d9", name: "subagent__wait", display: icon("person.2"), arguments: ["names": ["toolcull-app"]], status: "ok", durationMs: 252_400),
        .init(id: "d10", name: "background_job__cancel", display: icon("gearshape.2"), arguments: ["job_id": "job-3"], status: "ok", durationMs: 41),
        .init(id: "d11", name: "read", display: icon("doc.text"), arguments: ["path": "clients/apple/Oppi/Features/Chat/Timeline/Tool/NotebookCellView.swift"], status: "ok", durationMs: 11),
        // A tool no producer names an icon for: the status symbol leads.
        .init(id: "d12", name: "notebook_todo", arguments: ["text": "Re-capture the call rows"], status: "error", durationMs: 22, error: "Notebook is locked by another session."),
        // Still running when the script ended.
        .init(id: "d13", name: "subagent__wait", display: icon("person.2"), arguments: ["names": ["toolcull-app"]], status: "unfinished", durationMs: 30),
        // A third-party tool whose icon the chat has no drawing for: the chat's wrench.
        .init(id: "d14", name: "remember", display: icon("brain"), arguments: ["note": "Nested call titles land after review."], status: "ok", durationMs: 120),
    ], complete: true)

    private static let runningCode = """
    await tools.subagent__send({ name: "toolcull-app", message: "Also cover the video read text." });
    await tools.notebook_todo({ text: "Check nested call titles on the iPhone" });
    const busy = await tools.mcp__phone__calendar_events({ start: tomorrow, end: dayAfter });
    await tools.mcp__phone__calendar_create_event({ title: "Vet checkup", start: tomorrowAt("09:30"), end: tomorrowAt("10:00") });
    const answer = await tools.ask({ questions: [landing, followUp] });
    """

    private static let runningCalls = NestedToolCalls(calls: [
        .init(id: "r1", name: "subagent__send", display: icon("person.2"), arguments: ["name": "toolcull-app", "message": "Also cover the video read text."], status: "ok", durationMs: 210),
        .init(id: "r2", name: "notebook_todo", arguments: ["text": "Check nested call titles on the iPhone"], status: "ok", durationMs: 35),
        .init(id: "r3", name: "mcp__phone__calendar_events", display: phone("calendar_events", icon: "calendar"), arguments: ["start": "2026-12-19T00:00:00-08:00", "end": "2026-12-20T00:00:00-08:00"], status: "ok", durationMs: 4_210),
        .init(id: "r4", name: "mcp__phone__calendar_create_event", display: phone("calendar_create_event", icon: "calendar.badge.plus"), arguments: ["title": "Vet checkup", "start": "2026-12-19T09:30:00-08:00", "end": "2026-12-19T10:00:00-08:00", "calendarId": "Family"], status: "ok", durationMs: 9_870),
        .init(id: "r5", name: "ask", display: icon("questionmark.bubble"), arguments: [
            "questions": [
                ["id": "landing", "question": "Land the worker's branch now?", "options": [["value": "yes", "label": "Land it"], ["value": "later", "label": "Later"]]],
                ["id": "followUp", "question": "Cover iPad too?", "options": [["value": "no", "label": "No"]]],
            ],
            "allowCustom": true,
        ], status: "running", startedAt: (Date().timeIntervalSince1970 - 132) * 1000),
    ], complete: true)

    // MARK: Strip

    /// The strip above the composer: a background-jobs surface with running rows (its working mark), a
    /// Subagents chat view counting up, and an extension's notice.
    private func applyStrip() {
        let now = Date().timeIntervalSince1970 * 1000
        // Every state but error and warning, which would turn the pill from running to their own tone.
        let jobStates: [(title: String, state: String)] = [
            ("sim-pool test", "running"), ("bun run check", "running"), ("swift build", "success"),
            ("deploy relay", "queued"), ("nightly audit", "inactive"),
        ]
        let jobRows = jobStates.enumerated().map { index, job in
            ExtensionUIActivityRow(
                id: "job-\(index)", title: job.title, subtitle: nil, detail: nil, state: job.state, progress: nil,
                link: nil, children: nil, since: now - Double(index + 1) * 40_000
            )
        }
        let jobs = ExtensionUINativeSurface(
            version: 1, id: "background-jobs", source: "widget",
            presentation: ExtensionUINativePresentation(style: "surfacePanel", title: "Jobs", subtitle: "2 running"),
            blocks: [.activityList(base: ExtensionUIBlockBase(id: "jobs", accessibility: nil), rows: jobRows)],
            fallback: nil
        )
        let subagents = ChatViewPill(
            id: "subagents", title: "Subagents", symbol: "person.2",
            status: .init(text: "2 running", tone: "accent"), since: now - 252_000
        )
        notice.apply(.init(entries: [.init(
            id: UUID(), message: "Deploy finished: oppi-relay v41 is live.", notifyType: "info",
            source: .extensionNotify(name: "Deploys")
        )], isExpanded: false), palette: root.themeStore.selectedThemeID.palette)
        // Leading rather than the chat's trailing place, so a phone-width capture shows it beside the pills.
        strip.setStripAccessories(leading: [notice], trailing: [])
        strip.apply(.init(
            surface: ExtensionSurfaceState(nativeSurfaces: ["jobs": ExtensionNativeSurfaceState(key: "jobs", surface: jobs)]),
            messageQueue: nil,
            themeID: root.themeStore.selectedThemeID,
            collapseRequestID: 0,
            chatViews: [subagents]
        ))
    }

    // MARK: Timeline

    private func makeConfiguration() -> ChatTimelineConfiguration {
        ChatTimelineConfiguration(
            items: reducer.items,
            hiddenCount: 0,
            renderWindowStep: 60,
            streamingAssistantID: nil,
            sessionId: Self.sessionID,
            workspaceId: "preview-workspace",
            onFork: { _ in },
            onOpenChatReader: { [weak self] payload in self?.openReader(payload) },
            onBackSwipe: {},
            onShowEarlier: {},
            scrollController: scrollController,
            reducer: reducer,
            toolOutputStore: reducer.toolOutputStore,
            toolArgsStore: reducer.toolArgsStore,
            toolSegmentStore: reducer.toolSegmentStore,
            toolDetailsStore: reducer.toolDetailsStore,
            sessionContent: connection.sessionContent,
            iconAssetCache: connection.iconAssetCache,
            audioPlayer: connection.audioPlayer
        )
    }

    private func openReader(_ payload: ChatReaderPayload) {
        payloadStore.removeAll()
        let route = payloadStore.store(payload)
        Router.push(ChatReaderViewController(target: route, store: payloadStore, navigation: navigation), from: self)
    }
}
#endif
