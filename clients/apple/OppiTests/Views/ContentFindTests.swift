import Testing
import UIKit
@testable import Oppi

/// Find over content drawn in parts (a table's cells and a long file's chunks,
/// searched as one text by `SegmentedFindSession`), and which screen ⌘F opens.
@Suite("Content find")
@MainActor
struct ContentFindTests {
    /// A body that records the matches the session asks it to show.
    private final class Body: UIView, SegmentedFindable {
        var text: SegmentedFindText
        var marked: [NSRange] = []
        /// Every set of marks, in order.
        var markings: [[NSRange]] = []
        var shown: [Int] = []
        /// While set, searches wait for their text here instead of getting it at once.
        var holdsText = false
        var held: [@MainActor (SegmentedFindText) -> Void] = []
        var activeFindInteraction: UIFindInteraction? { nil }

        init(_ segments: [(start: Int, text: String)]) {
            text = SegmentedFindText(starts: segments.map(\.start), texts: segments.map(\.text))
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        func findText(then: @escaping @MainActor (SegmentedFindText) -> Void) {
            if holdsText { held.append(then) } else { then(text) }
        }

        func markFindMatches(_ matches: [NSRange]) {
            marked = matches
            markings.append(matches)
        }

        func showFindMatch(at index: Int) { shown.append(index) }
    }

    private static let table = DelimitedTableFindIndex(
        headers: ["City", "Country", "Note"],
        rows: [
            ["Paris", "France", ""],
            ["Lyon", "France", "south of paris"],
            ["Bern", "Switzerland", "Capital"],
        ],
        order: [0, 1, 2],
        columnCount: 3
    )

    @Test func tableMatchesAreCaseInsensitiveAndMapBackToTheirCells() {
        let index = Self.table
        let found = index.text.matches(of: "PARIS", options: .init())
        #expect(found.count == 2, "\"Paris\" and \"paris\": case is ignored by default")
        let cells = found.compactMap { index.cell(at: $0) }
        #expect(cells.map(\.cell) == [
            .init(dataRow: 0, column: 0),
            .init(dataRow: 1, column: 2),
        ])
        #expect(cells.map(\.range) == [NSRange(location: 0, length: 5), NSRange(location: 9, length: 5)])
    }

    @Test func tableHeadersAreSearchedAndEmptyCellsAreSkipped() {
        let index = Self.table
        let found = index.text.matches(of: "country", options: .init())
        #expect(found.compactMap { index.cell(at: $0)?.cell } == [.init(dataRow: nil, column: 1)])
        // Eleven cells, one of them empty.
        #expect(index.text.starts.count == 11)
    }

    @Test func caseSensitiveSearchFollowsTheOptions() {
        let found = Self.table.text.matches(of: "Paris", options: .init(caseSensitive: true))
        #expect(found.compactMap { Self.table.cell(at: $0)?.cell } == [.init(dataRow: 0, column: 0)])
    }

    /// A sorted grid searches in the order drawn, and a match still names the
    /// row it is in, wherever the sort drew it.
    @Test func sortedTableSearchesInDrawnOrder() {
        let sorted = DelimitedTableFindIndex(
            headers: ["City", "Country", "Note"],
            rows: [["Paris", "France", ""], ["Lyon", "France", "south of paris"], ["Bern", "Switzerland", "Capital"]],
            order: [2, 1, 0],
            columnCount: 3
        )
        let found = sorted.text.matches(of: "france", options: .init())
        #expect(found.compactMap { sorted.cell(at: $0)?.cell.dataRow } == [1, 0])
    }

    @Test func aRangeNoOneCellHoldsMapsToNothing() {
        // "City" runs 0..<4 and "Country" starts at 5: a range from 2 to 7 spans both.
        #expect(Self.table.cell(at: NSRange(location: 2, length: 5)) == nil)
        #expect(Self.table.cell(at: NSRange(location: 4_000, length: 1)) == nil)
    }

    /// Next and Previous step through every match and wrap at both ends; each
    /// step shows its match. A new search marks every match and starts at the first.
    @Test func sessionStepsAndWrapsThroughMatches() async {
        let body = Body([(0, "one two"), (100, "two three two")])
        let session = SegmentedFindSession(body: body)
        session.performSearch(query: "two", options: nil)
        await session.search?.value
        let all = [NSRange(location: 4, length: 3), NSRange(location: 100, length: 3), NSRange(location: 110, length: 3)]
        #expect(session.matches == all)
        #expect(body.marked == all, "every match is marked")
        #expect(session.highlightedResultIndex == 0)
        #expect(body.shown.last == 0)

        session.highlightNextResult(in: .backward)
        #expect(session.highlightedResultIndex == 2, "previous from the first wraps to the last")
        #expect(body.shown.last == 2)

        session.highlightNextResult(in: .forward)
        #expect(session.highlightedResultIndex == 0, "next from the last wraps to the first")

        session.highlightNextResult(in: .forward)
        #expect(session.highlightedResultIndex == 1)
        #expect(body.shown.last == 1)

        session.performSearch(query: "nothing", options: nil)
        await session.search?.value
        #expect(session.resultCount == 0)
        #expect(session.highlightedResultIndex == NSNotFound)
        #expect(body.marked.isEmpty, "no match clears the marks")
    }

    /// A content change neither searches nor shows a match; the next Next or
    /// Previous searches the new content and steps from the same place.
    @Test func aContentChangeWaitsForTheNextStep() async {
        let body = Body([(0, "two two two")])
        let session = SegmentedFindSession(body: body)
        session.performSearch(query: "two", options: nil)
        await session.search?.value
        session.highlightNextResult(in: .forward)
        #expect(session.highlightedResultIndex == 1)
        let shown = body.shown
        let markings = body.markings.count

        body.text = SegmentedFindText(starts: [0], texts: ["two one two two two"])
        session.contentDidChange()
        #expect(session.search == nil, "no search runs")
        #expect(body.shown == shown, "no match is shown, so nothing scrolls")
        #expect(body.markings.count == markings)

        session.highlightNextResult(in: .forward)
        await session.search?.value
        #expect(session.matches.map(\.location) == [0, 8, 12, 16])
        #expect(session.highlightedResultIndex == 2)
        #expect(body.shown.last == 2)

        body.text = SegmentedFindText(starts: [0], texts: ["one two"])
        session.contentDidChange()
        session.highlightNextResult(in: .backward)
        await session.search?.value
        #expect(session.matches == [NSRange(location: 4, length: 3)])
        #expect(session.highlightedResultIndex == 0)
    }

    /// A content change while a search waits for its text searches the new
    /// content again and shows its match, as the search was going to.
    @Test func aContentChangeDuringASearchSearchesAgain() async {
        let body = Body([(0, "alpha")])
        let session = SegmentedFindSession(body: body)
        body.holdsText = true
        session.performSearch(query: "two", options: nil)
        body.text = SegmentedFindText(starts: [0], texts: ["one two two"])
        session.contentDidChange()
        body.holdsText = false

        for then in body.held { then(body.text) }
        await session.search?.value
        let found = [NSRange(location: 4, length: 3), NSRange(location: 8, length: 3)]
        #expect(session.matches == found)
        #expect(body.marked == found)
        #expect(body.shown == [0])
    }

    /// A search that lands after a newer one finished never shows.
    @Test func aLateSearchIsDropped() async {
        let body = Body([(0, "alpha beta alpha")])
        let session = SegmentedFindSession(body: body)
        body.holdsText = true
        session.performSearch(query: "alpha", options: nil)
        body.holdsText = false
        session.performSearch(query: "beta", options: nil)
        await session.search?.value
        let beta = [NSRange(location: 6, length: 4)]
        #expect(session.matches == beta)

        // The first search gets its text only now, after the second finished.
        for then in body.held { then(body.text) }
        await session.search?.value
        #expect(session.matches == beta)
        #expect(!body.markings.contains([NSRange(location: 0, length: 5), NSRange(location: 11, length: 5)]),
                "the late search's matches are never marked")
    }

    /// Content that changes while its text builds: the running build answers
    /// only the searches that asked before the change, and a search after it
    /// gets the new content's text.
    @Test func aChangeDuringABuildBuildsAgain() async {
        let cache = FindTextCache<String>()
        // The old build finishes only after the new one has answered.
        let (release, releaser) = AsyncStream<Void>.makeStream()
        let answers = Answers()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            cache.value(building: {
                for await _ in release { break }
                return "old"
            }, then: { value in
                answers.values.append(value)
                if answers.values.count == 2 { done.resume() }
            })
            cache.invalidate()
            cache.value(building: { "new" }, then: { value in
                answers.values.append(value)
                releaser.yield()
            })
        }
        #expect(answers.values == ["new", "old"])
        #expect(cache.value == "new", "the old content's text is not kept")
    }

    private final class Answers {
        var values: [String] = []
    }

    // MARK: Which screen ⌘F opens

    /// A screen that shows a text view Find searches, and answers Find as the
    /// file viewer, the reader and the browser do.
    private final class PageScreen: UIViewController, FindHosting {
        let page = UITextView()
        var findableContent: (any FindableContent)? { page }

        override var canBecomeFirstResponder: Bool { true }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            canPerformFind(action) ?? super.canPerformAction(action, withSender: sender)
        }

        override func find(_ sender: Any?) { performFind(forward: nil) }

        override func viewDidLoad() {
            super.viewDidLoad()
            page.text = "a page"
            page.isFindInteractionEnabled = true
            page.frame = CGRect(x: 0, y: 0, width: 200, height: 200)
            view.addSubview(page)
        }
    }

    /// Two panes side by side: `first` on the left, `second` on the right, in
    /// `window`. The window is shown but not made key, so suites running
    /// beside this one keep theirs.
    private func showSideBySide(
        _ first: UIViewController,
        _ second: UIViewController,
        in window: UIWindow? = nil
    ) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = window ?? UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let root = UIViewController()
        window.rootViewController = root
        for (index, screen) in [first, second].enumerated() {
            root.addChild(screen)
            screen.view.frame = CGRect(x: CGFloat(index) * 400, y: 0, width: 400, height: 600)
            root.view.addSubview(screen.view)
            screen.didMove(toParent: root)
        }
        window.isHidden = false
        return window
    }

    /// The focused pane's own search bar wins over a file shown in the other
    /// pane; the file answers only when it is the screen asked first.
    @Test func theFocusedPanesSearchBarBeatsAnotherPanesContent() throws {
        let list = UIViewController()
        let search = UISearchController(searchResultsController: nil)
        list.navigationItem.searchController = search
        let file = PageScreen()
        let window = try showSideBySide(list, file)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        guard case .search(let found, let screen)? = LiveKeyboardCommandSurface.findTarget(in: [list, file]) else {
            Issue.record("the focused list's search bar answers")
            return
        }
        #expect(found === search && screen === list)

        guard case .content(let content)? = LiveKeyboardCommandSurface.findTarget(in: [file, list]) else {
            Issue.record("the focused file answers with its page")
            return
        }
        #expect(content === file.page)
    }

    /// A file the person left still holds the keyboard when another pane takes
    /// the focus. ⌘F passes it by: the window answers, and opens the focused
    /// pane's search bar.
    @Test func aFileOutsideTheFocusedPaneLeavesFindToTheWindow() throws {
        let appRoot = makeTestAppRoot()
        appRoot.navigation.app.launchPhase = .ready
        appRoot.navigation.app.showOnboarding = false
        let list = UIViewController()
        let search = UISearchController(searchResultsController: nil)
        list.navigationItem.searchController = search
        let file = PageScreen()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = AppWindow(windowScene: scene)
        window.traitOverrides.appRootEnvironment = appRoot
        // The list's stack is the later child, so it is the focused screen.
        _ = try showSideBySide(file, UINavigationController(rootViewController: list), in: window)
        // A search presents only in the key window. The test runs in one turn
        // of the main actor and gives the key back before it ends, so no other
        // suite sees this window as key.
        let previousKey = scene.keyWindow
        window.makeKey()
        window.layoutIfNeeded()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
            previousKey?.makeKey()
        }
        #expect(Router.focusedScreen(in: window) === list)
        #expect(file.becomeFirstResponder())

        let find = #selector(UIResponder.find(_:))
        #expect(!file.canPerformAction(find, withSender: nil))
        #expect(file.target(forAction: find, withSender: nil) as? UIWindow === window,
                "⌘F goes up the responder chain from the file to the window")
        window.find(nil)
        #expect(search.isActive, "the focused list's search opens")
        #expect(!file.page.isFirstResponder, "the file's own find stays closed")
    }
}
