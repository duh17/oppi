import PDFKit
import UIKit
import WebKit

/// Content the system find bar (`UIFindInteraction`) searches: a text view, web
/// view or PDF with Find turned on, or a body that drives the bar with a find
/// session of its own (Markdown, a terminal, a table). A view opts in by
/// carrying an interaction; the screens that show it find it through
/// `findableContent` and never ask what kind of content it is.
@MainActor
protocol FindableContent: UIView {
    /// The interaction the find bar drives; nil while Find is off.
    var activeFindInteraction: UIFindInteraction? { get }
    /// Shows the find bar (or a view-specific search control, such as a large
    /// table's filter field) over this content.
    func presentFind()
}

extension UITextView: FindableContent {
    var activeFindInteraction: UIFindInteraction? { findInteraction }
}

extension WKWebView: FindableContent {
    var activeFindInteraction: UIFindInteraction? { findInteraction }
}

extension PDFView: FindableContent {
    // PDFKit's interaction is not optional in Swift, though it is nil while Find
    // is off. Its `isFindInteractionEnabled` reads false even once set: ask the
    // interaction itself.
    var activeFindInteraction: UIFindInteraction? { findInteraction }
}

extension FindableContent {
    /// Shows the find bar over this content. The bar rides on the first responder.
    func presentFind() {
        becomeFirstResponder()
        activeFindInteraction?.presentFindNavigator(showingReplace: false)
    }

    /// Whether the content shows on screen now: in a window, with no hidden
    /// view above it. A page fading in mid-transition counts, as it does for
    /// `findableContent`.
    var isShownForFind: Bool {
        guard window != nil else { return false }
        var view: UIView? = self
        while let current = view {
            if current.isHidden { return false }
            view = current.superview
        }
        return true
    }
}

extension UIView {
    /// The content in this view the find bar searches: the view itself, else
    /// its first descendant that is not hidden and carries a find interaction.
    /// A page fading in mid-transition still counts.
    var findableContent: (any FindableContent)? {
        guard !isHidden else { return nil }
        if let content = self as? any FindableContent, content.activeFindInteraction != nil { return content }
        for subview in subviews {
            if let found = subview.findableContent { return found }
        }
        return nil
    }
}

/// A screen that shows content the system Find searches: a file viewer, the
/// reader, the browser. Its bar offers Find while it has some. Edit ▸ Find,
/// Find Next and Find Previous (⌘F, ⌘G, ⇧⌘G) reach it through the
/// responder chain when it has the focus (`claimFindFocus`) and is in the
/// focused pane (`isInFocusedPane`), else through the window (`AppWindow`).
/// The screens that only hold content in passing (a chat's tool rows) are not
/// hosts, so the commands never search a row the person is not reading.
@MainActor
protocol FindHosting: UIViewController {
    /// The content the system Find searches on this screen now, if any.
    var findableContent: (any FindableContent)? { get }
}

/// A screen whose search stands in a row of its own, not in its bar (the Files tab). Find begins it.
@MainActor
protocol RowSearching: UIViewController {
    var searchesInRow: Bool { get }
    var isSearchingInRow: Bool { get }
    func beginRowSearch()
    func endRowSearch()
}

extension FindHosting {
    /// Takes the first responder as the screen appears, so ⌘F reaches it at
    /// once: the command goes to the first responder, and nothing in a page is
    /// one until it is touched. Only while nothing else in the window holds
    /// the keyboard (a field, the chat's keys), and only in the focused pane,
    /// so a file opening beside the chat never takes its keys.
    func claimFindFocus() {
        guard let window = viewIfLoaded?.window, window.firstResponderDescendant == nil, isInFocusedPane else { return }
        becomeFirstResponder()
    }

    /// Whether this screen is, or sits inside, the window's focused screen
    /// (`Router.focusedScreen`). Moving the focus to another pane leaves the
    /// first responder where it was, so a screen asks this before it answers Find.
    var isInFocusedPane: Bool {
        guard let window = viewIfLoaded?.window, let focused = Router.focusedScreen(in: window) else { return false }
        return sequence(first: self as UIViewController, next: \.parent).contains { $0 === focused }
    }

    /// Whether this screen answers `action` now: nil for an action that is
    /// not Find's, so the screen asks its superclass. Outside the focused pane
    /// it declines, so the command goes on to the window (`AppWindow`), which
    /// asks the focused pane first.
    func canPerformFind(_ action: Selector) -> Bool? {
        switch action {
        case #selector(UIResponder.find(_:)), #selector(UIResponder.findNext(_:)), #selector(UIResponder.findPrevious(_:)):
            isInFocusedPane && findableContent != nil
        default:
            nil
        }
    }

    /// Runs Find (`forward` nil), Find Next or Find Previous in the content.
    func performFind(forward: Bool?) {
        guard let content = findableContent else { return }
        switch forward {
        case nil: content.presentFind()
        case true?: content.activeFindInteraction?.findNext()
        case false?: content.activeFindInteraction?.findPrevious()
        }
    }
}

extension UIViewController {
    /// The findable content this screen shows: its own or an enclosing host's
    /// (a reader's page sits inside the reader), else a shown child's (a viewer
    /// in a file list's detail column).
    var shownFindableContent: (any FindableContent)? {
        var current: UIViewController? = self
        while let controller = current {
            if let content = (controller as? any FindHosting)?.findableContent, content.isShownForFind { return content }
            current = controller.parent
        }
        return descendantFindableContent
    }

    private var descendantFindableContent: (any FindableContent)? {
        for child in children where child.viewIfLoaded?.window != nil {
            if let content = (child as? any FindHosting)?.findableContent, content.isShownForFind { return content }
            if let found = child.descendantFindableContent { return found }
        }
        return nil
    }
}

/// How a body that draws its own find marks shows them, as a text view shows
/// its own: the current match solid yellow, every other match dim.
enum FindMatchStyle {
    static func attributes(current: Bool) -> [NSAttributedString.Key: Any] {
        current
            ? [.backgroundColor: UIColor.systemYellow, .foregroundColor: UIColor.black]
            : [.backgroundColor: UIColor.systemGray.withAlphaComponent(0.4)]
    }
}

/// The text Find searches in a body drawn in parts (the chunks of a long
/// output, the cells of a table), made once per content: each part's text and
/// its UTF-16 start in the whole. A match never spans two parts.
struct SegmentedFindText: Sendable {
    let starts: [Int]
    let index: ReaderFindIndex

    init(starts: [Int], texts: [String]) {
        self.starts = starts
        index = ReaderFindIndex(texts: texts)
    }

    /// Every match of `query`, in order, as ranges of the whole.
    func matches(of query: String, options: ReaderFindIndex.Options) -> [NSRange] {
        index.matches(for: query, options: options)
            .map { NSRange(location: starts[$0.segment] + $0.range.location, length: $0.range.length) }
    }
}

/// What a body builds once per content for Find, built off the main thread on
/// the first search and kept until the body says its content changed.
@MainActor
final class FindTextCache<Value: Sendable> {
    /// The searches waiting on one build.
    @MainActor
    private final class Waiting {
        var callers: [@MainActor (Value) -> Void] = []
    }

    private(set) var value: Value?
    /// Who waits on the build of the current content, while it runs.
    private var waiting: Waiting?

    /// The content changed: the next search builds again. A build already
    /// running answers only the searches that asked before now, and is not kept.
    func invalidate() {
        value = nil
        waiting = nil
    }

    /// Calls `then` with the value, running `build` off the main thread first
    /// when there is none.
    func value(building build: @escaping @Sendable () async -> Value, then: @escaping @MainActor (Value) -> Void) {
        if let value {
            then(value)
            return
        }
        if let waiting {
            waiting.callers.append(then)
            return
        }
        let mine = Waiting()
        mine.callers = [then]
        waiting = mine
        Task { [weak self] in
            let built = await Task.detached(priority: .userInitiated) { await build() }.value
            guard let self else { return }
            if waiting === mine {
                value = built
                waiting = nil
            }
            for then in mine.callers { then(built) }
        }
    }
}

/// A body that draws its text in parts and finds in all of them as one text:
/// `SegmentedFindSession` searches the parts and the body shows the matches.
@MainActor
protocol SegmentedFindable: FindableContent {
    /// Calls `then` with the text Find searches (`FindTextCache`).
    func findText(then: @escaping @MainActor (SegmentedFindText) -> Void)
    /// Marks every match, as ranges of the whole in order, dimly; empty clears every mark.
    func markFindMatches(_ matches: [NSRange])
    /// Scrolls to the match at `index` of the marked ones and marks it as the current one.
    func showFindMatch(at index: Int)
}

/// The matches Find shows in a body drawn as chunks of text views, as ranges
/// of the whole. A chunk's text is marked as it is installed (`marking`), so
/// a body installs its chunks' text again when the marks change.
struct ChunkedFindMarks {
    private(set) var matches: [NSRange] = []
    private(set) var current: Int?

    /// Marks `matches` from now on, none of them current; empty clears every mark.
    mutating func mark(_ matches: [NSRange]) {
        self.matches = matches
        current = nil
    }

    mutating func select(_ index: Int) {
        current = matches.indices.contains(index) ? index : nil
    }

    /// The current match, as a range of the whole.
    var currentMatch: NSRange? { current.map { matches[$0] } }

    /// `text`, which shows `chunk` of the whole, with the matches in it marked
    /// (`FindMatchStyle`); `text` itself when none fall in it.
    func marking(_ text: NSAttributedString, chunk: Range<Int>) -> NSAttributedString {
        var low = 0
        var high = matches.count
        while low < high {
            let middle = (low + high) / 2
            if matches[middle].location < chunk.lowerBound { low = middle + 1 } else { high = middle }
        }
        var marked: NSMutableAttributedString?
        for index in low ..< matches.count where matches[index].location < chunk.upperBound {
            let local = NSRange(location: matches[index].location - chunk.lowerBound, length: matches[index].length)
            guard NSMaxRange(local) <= text.length else { continue }
            if marked == nil { marked = NSMutableAttributedString(attributedString: text) }
            marked?.addAttributes(FindMatchStyle.attributes(current: index == current), range: local)
        }
        return marked ?? text
    }

    /// Scrolls `scroller` so the current match shows with room around it, when
    /// it is in `textView`, which shows `chunk` of the whole.
    func reveal(in scroller: UIScrollView, textView: UITextView, chunk: Range<Int>) {
        guard let match = currentMatch, chunk.contains(match.location) else { return }
        let range = NSRange(location: match.location - chunk.lowerBound, length: match.length)
        guard NSMaxRange(range) <= textView.textStorage.length else { return }
        textView.layoutIfNeeded()
        let glyphs = textView.layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let rect = textView.layoutManager.boundingRect(forGlyphRange: glyphs, in: textView.textContainer)
            .offsetBy(dx: textView.textContainerInset.left, dy: textView.textContainerInset.top)
        scroller.scrollRectToVisible(textView.convert(rect, to: scroller).insetBy(dx: -24, dy: -80), animated: true)
    }
}

/// One search of a `SegmentedFindable` body: its matches, as ranges of the
/// whole, and the one shown. It searches off the main thread; a search that
/// lands after a newer one started is dropped. Next and Previous wrap at the ends,
/// and search again first when the content changed since the last search.
@MainActor
final class SegmentedFindSession: UIFindSession {
    private weak var body: (any SegmentedFindable)?
    private(set) var matches: [NSRange] = []
    private var cursor = ReaderFindCursor(count: 0)
    /// Bumped by each search, so a result that lands late answers only the latest.
    private var generation = 0
    private var query = ""
    private var options = ReaderFindIndex.Options()
    /// The search running now, if any.
    private(set) var search: Task<Void, Never>?
    /// The content changed since the matches were found.
    private var isStale = false
    /// What the search running now shows when it lands, if one runs.
    private var pending: (index: Int, step: UITextStorageDirection?)?

    init(body: any SegmentedFindable) {
        self.body = body
        super.init()
        searchResultDisplayStyle = .currentAndTotal
    }

    override var resultCount: Int { matches.count }

    override var highlightedResultIndex: Int { matches.isEmpty ? NSNotFound : cursor.index }

    override var supportsReplacement: Bool { false }

    override var allowsReplacementForCurrentlyHighlightedResult: Bool { false }

    override func performSearch(query: String, options: UITextSearchOptions?) {
        self.query = query
        self.options = ReaderFindIndex.Options(options)
        run(showing: 0)
    }

    /// The body's content changed and it cleared its marks. A search still
    /// running starts again on the new content and shows what it was going to.
    /// Otherwise the next Next or Previous searches the new content; nothing
    /// scrolls, and the bar keeps its count until then.
    func contentDidChange() {
        if let pending {
            run(showing: pending.index, step: pending.step)
            return
        }
        generation += 1
        search?.cancel()
        search = nil
        isStale = true
    }

    /// Searches for the query and shows the match at `index`, or the one after
    /// or before it when `step` says which way.
    private func run(showing index: Int, step: UITextStorageDirection? = nil) {
        generation += 1
        let mine = generation
        search?.cancel()
        search = nil
        isStale = false
        pending = (index, step)
        guard !query.isEmpty, let body else {
            finish([], showing: index, step: step)
            return
        }
        let query = query
        let options = options
        body.findText { [weak self] text in
            guard let self, mine == generation else { return }
            search = Task { [weak self] in
                // Cancelling the search (a newer one started) stops the match loop too.
                let found = await withCancellableDetachedTask(priority: .userInitiated) { text.matches(of: query, options: options) }
                guard let self, let found, mine == generation else { return }
                finish(found, showing: index, step: step)
            }
        }
    }

    override func highlightNextResult(in direction: UITextStorageDirection) {
        if isStale {
            run(showing: cursor.index, step: direction)
            return
        }
        guard !matches.isEmpty else { return }
        cursor.step(forward: direction == .forward)
        body?.showFindMatch(at: cursor.index)
        body?.activeFindInteraction?.updateResultCount()
    }

    override func invalidateFoundResults() {
        generation += 1
        search?.cancel()
        search = nil
        isStale = false
        pending = nil
        matches = []
        cursor = ReaderFindCursor(count: 0)
        body?.markFindMatches([])
    }

    private func finish(_ found: [NSRange], showing index: Int, step: UITextStorageDirection?) {
        pending = nil
        matches = found
        cursor = ReaderFindCursor(count: found.count, index: index)
        if let step { cursor.step(forward: step == .forward) }
        body?.markFindMatches(found)
        if !found.isEmpty { body?.showFindMatch(at: cursor.index) }
        body?.activeFindInteraction?.updateResultCount()
    }
}

extension ReaderFindIndex.Options {
    /// What the find bar's options ask for: case and how much of a word to match.
    init(_ options: UITextSearchOptions?) {
        guard let options else {
            self.init()
            return
        }
        let words: Words = switch options.wordMatchMethod {
        case .startsWith: .startsWith
        case .fullWord: .fullWord
        default: .contains
        }
        self.init(caseSensitive: !options.stringCompareOptions.contains(.caseInsensitive), words: words)
    }
}
