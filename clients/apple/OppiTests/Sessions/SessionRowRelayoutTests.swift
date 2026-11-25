import Testing
import UIKit
@testable import Oppi

/// A session row's cell must always be tall enough for the rows it draws.
///
/// A list measures an item once and keeps that height. A row then changes its
/// own constraints — a locked row hiding its first detail line, a search
/// snippet, a Thread strip, or a Thread control — and none of that goes through
/// the list's snapshot. The cell has to be measured again, or the taller
/// content is squeezed into the old height and its detail lines are drawn on
/// top of each other.
@MainActor
@Suite("Session row relayout")
struct SessionRowRelayoutTests {
    private func richSession() -> Session {
        var session = Session(
            id: "row-relayout-session",
            workspaceId: "w1",
            workspaceName: "tools",
            name: "start server",
            status: .ready,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastActivity: Date(timeIntervalSince1970: 1_700_010_800),
            messageCount: 30,
            tokens: TokenUsage(input: 1_000, output: 200),
            cost: 2.4
        )
        session.model = "openai-codex/gpt-6-luna"
        session.contextTokens = 87_000
        session.contextWindow = 272_000
        session.changeStats = SessionChangeStats(
            mutatingToolCalls: 3,
            compactionCount: 1,
            filesChanged: 3,
            changedFiles: ["a.swift", "b.swift", "c.swift"]
        )
        return session
    }

    private var rowContent: SessionListRowContent {
        let session = richSession()
        return SessionListRowContent(
            entry: SessionListEntry(session: session, thread: nil, outsideRoot: nil),
            presentation: SessionRowPresentationBuilder.make(session: session, workspaceContext: "tools"),
            statuses: [:]
        )
    }

    private var rowActions: SessionListRowActions {
        SessionListRowActions(
            open: { _ in },
            toggleThread: { _ in },
            toggleStoppedMembers: { _ in },
            stop: { _ in },
            resume: { _ in },
            delete: { _ in nil },
            lockTarget: { _ in nil }
        )
    }

    /// The real session list, hosted at iPhone portrait width with one row whose
    /// details are on.
    private func makeList() -> (list: SessionListCollection<Int, Int, Int, Int>, window: UIWindow) {
        let root = makeTestAppRoot(
            sessionRows: SessionRowDisplayStore(fixed: SessionRowDisplay())
        )
        let list = SessionListCollection<Int, Int, Int, Int>(
            root: root,
            appearance: .plain,
            actions: rowActions,
            iconAssetCache: { nil },
            configureRow: { _, _ in },
            onToggle: { _ in }
        )
        let controller = UIViewController()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 800))
        list.collectionView.translatesAutoresizingMaskIntoConstraints = false
        controller.view.addSubview(list.collectionView)
        NSLayoutConstraint.activate([
            list.collectionView.topAnchor.constraint(equalTo: controller.view.topAnchor),
            list.collectionView.bottomAnchor.constraint(equalTo: controller.view.bottomAnchor),
            list.collectionView.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor),
            list.collectionView.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor),
        ])
        window.rootViewController = controller
        window.makeKeyAndVisible()
        window.layoutIfNeeded()

        var snapshot = SessionListCollection<Int, Int, Int, Int>.Snapshot()
        snapshot.appendSection(0)
        snapshot.append(sessions: [rowContent.entry], to: 0, item: { _ in 0 }, content: { _ in rowContent })
        list.apply(snapshot)
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        list.collectionView.layoutIfNeeded()
        return (list, window)
    }

    private func itemHeight(_ list: SessionListCollection<Int, Int, Int, Int>) -> CGFloat {
        list.collectionView.layoutIfNeeded()
        return list.collectionView
            .layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?
            .frame.height ?? -1
    }

    /// The row the list's cell draws.
    private func rowView(in list: SessionListCollection<Int, Int, Int, Int>) -> SessionRowView? {
        func find(_ view: UIView) -> SessionRowView? {
            if let row = view as? SessionRowView { return row }
            for subview in view.subviews {
                if let row = find(subview) { return row }
            }
            return nil
        }
        return list.collectionView.visibleCells.compactMap { find($0) }.first
    }

    /// Frames of the labels the row draws, by their text.
    private func label(_ text: String, in view: UIView) -> UILabel? {
        if let label = view as? UILabel, label.text == text { return label }
        for subview in view.subviews {
            if let label = label(text, in: subview) { return label }
        }
        return nil
    }

    /// A locked row hides its first detail line, and a lower row is one line
    /// shorter for it. The row rearranges those constraints itself, outside any
    /// snapshot, so the list must measure the cell again.
    @Test func rowThatHidesItsDetailLineIsMeasuredAgain() throws {
        let (list, window) = makeList()
        defer { window.isHidden = true }

        let unlockedHeight = itemHeight(list)
        #expect(unlockedHeight > 0, "The row never measured")

        let row = try #require(rowView(in: list), "No session row in the list's cell")
        let presentation = SessionRowPresentationBuilder.make(session: richSession(), workspaceContext: "tools")
        // What `SessionListEntryContentView.apply` does for a locked session.
        row.apply(
            SessionRowView.Content(presentation: presentation, hidesDetails: true),
            display: .standard,
            themeID: .dark,
            iconAssetCache: nil
        )
        // Let the self-sizing invalidation land.
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        list.collectionView.layoutIfNeeded()

        let lockedHeight = itemHeight(list)
        #expect(
            lockedHeight < unlockedHeight - 0.5,
            "The cell kept the height it measured for two detail lines: \(lockedHeight) vs \(unlockedHeight)"
        )

        // Unlocking brings the context line back, and the two detail rows are
        // drawn apart, not on top of each other.
        row.apply(
            SessionRowView.Content(presentation: presentation),
            display: .standard,
            themeID: .dark,
            iconAssetCache: nil
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        list.collectionView.layoutIfNeeded()
        #expect(
            abs(itemHeight(list) - unlockedHeight) < 0.5,
            "The cell kept the locked height: \(itemHeight(list)) vs \(unlockedHeight)"
        )
        let workspace = try #require(label("tools", in: row))
        let gauge = try #require(label("32%", in: row))
        let workspaceFrame = workspace.convert(workspace.bounds, to: row)
        let gaugeFrame = gauge.convert(gauge.bounds, to: row)
        #expect(
            workspaceFrame.maxY <= gaugeFrame.minY + 0.5,
            "Detail rows overlap: workspace \(workspaceFrame), gauge \(gaugeFrame)"
        )
    }

    /// The Session Rows editor's preview is pinned over the list, so the list's
    /// first row must start below it — at a large text size too, where the
    /// preview is tall and a row would otherwise be drawn behind it.
    @Test func editorFormStartsBelowThePinnedPreviewAtALargeTextSize() async throws {
        let page = SessionRowDisplayEditorViewController(root: makeTestAppRoot())
        page.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: page)
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }

        /// The first row's frame, the pinned preview's frame, and the list's own,
        /// all in the page's coordinates.
        struct Layout {
            let row: CGRect
            let preview: CGRect
            let list: CGRect
            let previewIsAbove: Bool
        }
        func laidOut() -> Layout? {
            page.view.layoutIfNeeded()
            guard let box = Self.firstView(identified: "sessionRows.preview", in: page.view),
                  let pane = box.superview,
                  let cell = page.indexPath(for: .iconSize).flatMap({ page.collectionView.cellForItem(at: $0) })
            else { return nil }
            let subviews = page.view.subviews
            let paneIndex = subviews.firstIndex(of: pane) ?? -1
            let listIndex = subviews.firstIndex(of: page.collectionView) ?? .max
            return Layout(
                row: cell.convert(cell.bounds, to: page.view),
                preview: pane.convert(pane.bounds, to: page.view),
                list: page.collectionView.frame,
                previewIsAbove: paneIndex > listIndex
            )
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { laidOut() != nil },
                "the form did not lay out")
        // A pass of its own: the inset follows the preview's settled height.
        try await Task.sleep(for: .milliseconds(200))
        let laid = try #require(laidOut())

        #expect(laid.previewIsAbove, "the preview is not pinned over the list")
        #expect(laid.list.minY == 0, "the list is the page's whole height, not a pane under the preview")
        #expect(
            laid.row.minY >= laid.preview.maxY - 0.5,
            "the first row starts behind the pinned preview: row \(laid.row) vs preview \(laid.preview)"
        )
        #expect(
            page.collectionView.contentInset.top >= laid.preview.height - 0.5,
            "the list was not inset past the preview: \(page.collectionView.contentInset.top) vs \(laid.preview.height)"
        )
    }

    /// The first view in `view` carrying `identifier`.
    private static func firstView(identified identifier: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == identifier { return view }
        for subview in view.subviews {
            if let found = firstView(identified: identifier, in: subview) { return found }
        }
        return nil
    }
}
