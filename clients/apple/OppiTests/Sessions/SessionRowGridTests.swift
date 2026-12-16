import Testing
import UIKit
@testable import Oppi

/// A thread's rows share one column grid with the row above them: the strip and the stopped fold start
/// on the thread root's title column and end on its trailing text column, a first-level row starts one
/// title column in, and a lead's compact rows hang on its icon's center line. The list is the real one,
/// so the cells' own margins are in the measurement.
@MainActor
@Suite("Session row grid")
struct SessionRowGridTests {
    private let rootId = "thread-root"
    /// The rows of the thread `entries` draws, in list order.
    private let items = ["thread-root", "child-working", "grandchild", "stopped-members:thread-root"]

    private func session(
        _ id: String,
        _ name: String,
        status: SessionStatus,
        parent: String? = nil,
        minutesAgo: Double
    ) -> Session {
        Session(
            id: id,
            workspaceId: "oppi",
            workspaceName: "oppi",
            name: name,
            status: status,
            createdAt: Date(timeIntervalSince1970: 1_000 - minutesAgo * 60),
            lastActivity: Date(timeIntervalSince1970: 2_000 - minutesAgo * 60),
            messageCount: 4,
            tokens: TokenUsage(input: 1_000, output: 200),
            cost: 0.4,
            parentSessionId: parent
        )
    }

    /// An open thread with a live child whose card is open on its own working child, and a stopped child,
    /// so the strip, a first-level row, a compact row, and the stopped fold all draw.
    private var entries: [SessionListEntry] {
        let sessions = [
            session(rootId, "Plan the router migration", status: .ready, minutesAgo: 60),
            session("child-working", "Migrate the chat routes", status: .busy, parent: rootId, minutesAgo: 40),
            session("grandchild", "Write the route table", status: .busy, parent: "child-working", minutesAgo: 30),
            session("child-stopped", "Audit the old routes", status: .stopped, parent: rootId, minutesAgo: 35),
        ]
        return SessionListEntries.expanded(
            SessionListEntries.threads(listed: sessions, loaded: []),
            expandedRoots: [rootId, "child-working"],
            stoppedFolds: [:],
            attention: { _ in .none }
        ).rows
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

    private func content(_ entry: SessionListEntry) -> SessionListRowContent {
        SessionListRowContent(
            entry: entry,
            presentation: SessionRowPresentationBuilder.make(session: entry.session, workspaceContext: "oppi"),
            statuses: [:]
        )
    }

    /// An open thread with an open lead card whose fold is open or closed and a stopped worker behind it.
    private func cardFoldEntries(open: Bool) -> [SessionListEntry] {
        let sessions = [
            session(rootId, "Plan the router migration", status: .ready, minutesAgo: 60),
            session("child-working", "Migrate the chat routes", status: .busy, parent: rootId, minutesAgo: 40),
            session("grandchild", "Write the route table", status: .busy, parent: "child-working", minutesAgo: 30),
            session(
                "grandchild-stopped", "Audit the route table", status: .stopped,
                parent: "child-working", minutesAgo: 25
            ),
            session("child-stopped", "Audit the old routes", status: .stopped, parent: rootId, minutesAgo: 35),
        ]
        return SessionListEntries.expanded(
            SessionListEntries.threads(listed: sessions, loaded: []),
            expandedRoots: [rootId, "child-working"],
            stoppedFolds: open ? ["child-working": true] : [:],
            attention: { _ in .none }
        ).rows
    }

    /// The real list at iPhone portrait width, with the open thread's rows in it.
    private func makeList(rows: [SessionListEntry]) -> (
        list: SessionListCollection<Int, String, Int, Int>,
        window: UIWindow,
        rows: [SessionListEntry]
    ) {
        let list = SessionListCollection<Int, String, Int, Int>(
            root: makeTestAppRoot(),
            appearance: .plain,
            actions: rowActions,
            iconAssetCache: { nil },
            configureRow: { _, _ in },
            onToggle: { _ in }
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 800))
        let controller = UIViewController()
        list.collectionView.frame = window.bounds
        controller.view.addSubview(list.collectionView)
        window.rootViewController = controller
        window.makeKeyAndVisible()

        var snapshot = SessionListCollection<Int, String, Int, Int>.Snapshot()
        snapshot.appendSection(0)
        snapshot.append(sessions: rows, to: 0, item: { $0 }, content: { [self] entry in content(entry) })
        list.apply(snapshot)
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        list.collectionView.layoutIfNeeded()
        return (list, window, rows)
    }

    private func makeList() -> (
        list: SessionListCollection<Int, String, Int, Int>,
        window: UIWindow,
        rows: [SessionListEntry]
    ) {
        makeList(rows: entries)
    }

    private func descendants<T: UIView>(of root: UIView, _ type: T.Type) -> [T] {
        root.subviews.flatMap { ([$0 as? T].compactMap { $0 }) + descendants(of: $0, type) }
    }

    /// The views of `type` in the cell of `item`, in the collection view's coordinates.
    private func frames<T: UIView>(
        _ type: T.Type,
        ofItem item: Int,
        in list: SessionListCollection<Int, String, Int, Int>
    ) throws -> [CGRect] {
        let cell = try #require(list.collectionView.cellForItem(at: IndexPath(item: item, section: 0)))
        return descendants(of: cell, type).map { $0.convert($0.bounds, to: list.collectionView) }
    }

    /// The words a row draws, in the collection view's coordinates.
    private func labels(
        ofItem item: Int,
        in list: SessionListCollection<Int, String, Int, Int>
    ) throws -> [(text: String, frame: CGRect)] {
        let cell = try #require(list.collectionView.cellForItem(at: IndexPath(item: item, section: 0)))
        return descendants(of: cell, UILabel.self)
            .filter { !$0.isHidden && $0.bounds.width > 0 }
            .map {
                (
                    text: $0.text ?? $0.attributedText?.string ?? "",
                    frame: $0.convert($0.bounds, to: list.collectionView)
                )
            }
    }

    @Test func theThreadRowsShareTheRootRowsColumns() throws {
        let (list, window, rows) = makeList()
        defer { window.isHidden = true }
        #expect(rows.map(\.id) == items, "Not the rows this test measures")

        let strip = try #require(try frames(SessionThreadStripView.self, ofItem: 0, in: list).first)
        let fold = try #require(try frames(SessionListFoldControl.self, ofItem: 3, in: list).first)
        let rootRow = try #require(try frames(SessionRowView.self, ofItem: 0, in: list).first)
        let childRow = try #require(try frames(SessionRowView.self, ofItem: 1, in: list).first)
        let rootLabels = try labels(ofItem: 0, in: list)

        // The root row's two text columns, where its own words draw.
        let title = try #require(rootLabels.first { $0.text == rows[0].session.displayTitle })
        let titleColumn = title.frame.minX
        let textTrailing = try #require(rootLabels.map(\.frame.maxX).max())
        #expect(titleColumn > rootRow.minX, "The title column starts past the row's icon")
        let words = Comment(rawValue: rootLabels.map { "\($0.text)@\($0.frame.minX)" }.joined(separator: " | "))

        #expect(abs(strip.minX - titleColumn) < 0.5, words)
        #expect(abs(strip.maxX - textTrailing) < 0.5, "The strip ends at \(strip.maxX), not on the row's text edge \(textTrailing)")
        #expect(abs(fold.minX - titleColumn) < 0.5, "The stopped fold starts at \(fold.minX), not on the title column \(titleColumn)")
        #expect(abs(fold.maxX - textTrailing) < 0.5, "The stopped fold ends at \(fold.maxX), not on the row's text edge")
        #expect(
            abs(childRow.minX - titleColumn) < 0.5,
            "The child row starts at \(childRow.minX), so its icon is off the title column \(titleColumn)"
        )
    }

    /// The compact rows' guide line views, in the collection view's coordinates: only the 1.5 pt tree guides
    /// are that narrow (pixel-snapped to about 1.67 pt on a 3x screen).
    private func guideFrames(ofItem item: Int, in list: SessionListCollection<Int, String, Int, Int>) throws -> [CGRect] {
        try frames(UIView.self, ofItem: item, in: list).filter { abs($0.width - 1.5) < 0.25 }
    }

    /// A card's fold starts on the compact rows' text column, clear of the lead's guide; open, the guide runs
    /// through the fold cell to the stopped rows below; closed, it ends at the last live row.
    @Test func cardFoldSitsOnTheCompactTextColumnAndCarriesTheGuideWhenOpen() throws {
        let closedRows = cardFoldEntries(open: false)
        #expect(closedRows.map(\.id) == [
            rootId, "child-working", "grandchild", "stopped-members:child-working",
            "stopped-members:thread-root",
        ])
        let (closedList, closedWindow, _) = makeList(rows: closedRows)
        defer { closedWindow.isHidden = true }
        let closedFoldCell = try #require(closedList.collectionView.cellForItem(at: IndexPath(item: 3, section: 0)))
        let closedGuides = descendants(of: closedFoldCell, UIView.self).filter { abs($0.bounds.width - 1.5) < 0.25 }
        #expect(!closedGuides.isEmpty && closedGuides.allSatisfy { $0.isHidden }, "A closed card fold draws no guide")
        let closedIcon = try #require(try frames(SessionGridBadgeView.self, ofItem: 2, in: closedList).first)
        let closedCompactGuide = try #require(try guideFrames(ofItem: 2, in: closedList).first)
        #expect(abs(closedCompactGuide.maxY - closedIcon.midY) < 0.5, "Closed, the guide ends at the last live row")

        let openRows = cardFoldEntries(open: true)
        let (openList, openWindow, _) = makeList(rows: openRows)
        defer { openWindow.isHidden = true }
        let fold = try #require(try frames(SessionListFoldControl.self, ofItem: 3, in: openList).first)
        let compactName = try #require(try labels(ofItem: 2, in: openList).first { $0.text == "Write the route table" })
        #expect(abs(fold.minX - compactName.frame.minX) < 0.5, "The card's fold starts at the compact rows' text column")
        let liveIcon = try #require(try frames(SessionGridBadgeView.self, ofItem: 2, in: openList).first)
        let openGuide = try #require(try guideFrames(ofItem: 3, in: openList).first)
        #expect(abs(openGuide.midX - liveIcon.midX) < 0.5, "The card fold's guide sits on the lead's guide line")
        let foldCell = try #require(openList.collectionView.cellForItem(at: IndexPath(item: 3, section: 0)))
        let foldCellFrame = foldCell.convert(foldCell.bounds, to: openList.collectionView)
        #expect(openGuide.minY <= foldCellFrame.minY + 0.5, "The guide enters the open card's fold cell")
        #expect(openGuide.maxY >= foldCellFrame.maxY - 0.5, "The guide leaves the open card's fold cell")
        let stoppedIcon = try #require(try frames(SessionGridBadgeView.self, ofItem: 4, in: openList).first)
        let stoppedGuide = try #require(try guideFrames(ofItem: 4, in: openList).first)
        #expect(abs(stoppedGuide.maxY - stoppedIcon.midY) < 0.5, "The last stopped row ends the guide at its icon")
    }

    /// A lead's compact row centers its smaller icon on the lead's icon, where the tree guide drops, and
    /// the stopped fold sits at the first level, level with the thread's child rows.
    @Test func compactRowsHangOnTheLeadsIcon() throws {
        let (list, window, rows) = makeList()
        defer { window.isHidden = true }
        #expect(rows.map(\.id) == items, "Not the rows this test measures")
        #expect(rows[1].thread != nil && rows[1].isExpanded, "The lead's card is open")

        let child = try #require(try frames(SessionRowView.self, ofItem: 1, in: list).first)
        let leadIcon = try #require(try frames(SessionGridBadgeView.self, ofItem: 1, in: list).first)
        let compactIcon = try #require(try frames(SessionGridBadgeView.self, ofItem: 2, in: list).first)
        let fold = try #require(try frames(SessionListFoldControl.self, ofItem: 3, in: list).first)

        #expect(compactIcon.width < leadIcon.width, "The compact row's icon is smaller")
        #expect(abs(compactIcon.midX - leadIcon.midX) <= 0.5, "The compact icon is off the lead's center line")
        #expect(abs(fold.minX - child.minX) < 0.5, "The fold sat at another depth than the thread's children")
    }
}
