import Foundation
import Testing
import UIKit
import WebKit
@testable import Oppi

/// Pages in the real timeline: what is on screen doesn't jump when a page takes its height, a page
/// waits for its message, and a page scrolled away is a still of the same size.
@Suite("Live pages in the timeline", .serialized)
@MainActor
struct LivePageTimelineTests {
    private static func page(_ height: Int) -> String {
        "<!doctype html><body style=\"margin:0\"><div style=\"height:\(height)px;background:teal\">Page</div>"
    }

    private func harness(_ name: String, pages: [String: String]) -> WindowedTimelineHarness {
        NativeMarkdownPageView.pages = LivePageCenter(timing: .init(rest: .milliseconds(60), parkedFor: .milliseconds(400)))
        let windowed = makeWindowedTimelineHarness(sessionId: name, window: makeSceneWindow())
        windowed.connection.setAPIClientForTesting(makeTestURLProtocolClient())
        TestURLProtocol.handler = { @Sendable request in
            let url = try #require(request.url)
            let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "path" }?.value ?? ""
            let body = pages.first { path.hasSuffix($0.key) }?.value
            let response = try #require(HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil, headerFields: ["Content-Type": "text/html"]))
            return (Data((body ?? "{}").utf8), response)
        }
        return windowed
    }

    private func words(_ id: String, _ count: Int = 12) -> ChatItem {
        .assistantMessage(id: id, text: String(repeating: "Beans climb the fence by the south wall. ", count: count), timestamp: Date())
    }

    private func embed(_ id: String, _ file: String) -> ChatItem {
        .assistantMessage(id: id, text: "Here it is:\n\n![[\(file)]]\n\nTell me what to change.", timestamp: Date())
    }

    private func views(_ windowed: WindowedTimelineHarness) -> [NativeMarkdownPageView] {
        windowed.collectionView.visibleCells.flatMap { cell in timelineAllViews(in: cell.contentView).compactMap { $0 as? NativeMarkdownPageView } }
    }

    /// Where `view` is on screen at each frame until `end` holds.
    private func positions(of view: UIView, for seconds: Double) async throws -> [CGFloat] {
        var found: [CGFloat] = []
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(8))
            if view.window != nil { found.append(view.convert(CGPoint.zero, to: nil).y) }
        }
        return found
    }

    /// Each place it stood at and for how many looks, in order.
    private func runs(_ values: [CGFloat]) -> String {
        var found: [(CGFloat, Int)] = []
        for value in values {
            if let last = found.last, abs(last.0 - value) < 0.5 { found[found.count - 1].1 += 1 } else { found.append((value, 1)) }
        }
        return found.map { "\(Int($0.0)) x\($0.1)" }.joined(separator: ", ")
    }

    private func spread(_ values: [CGFloat]) -> CGFloat { (values.max() ?? 0) - (values.min() ?? 0) }

    /// `above`: how much of the page's message is above the screen, the second time into the page itself.
    @Test(arguments: [140, 500], [20, 120])
    func aReaderSeesNoJumpWhenThePageTakesItsHeight(_ height: Int, above: Int) async throws {
        let windowed = harness("live-page-jump-\(height)-\(above)", pages: ["p-\(height).html": Self.page(height)])
        defer { windowed.window.isHidden = true }
        let items = (0 ..< 10).map { words("pre-\($0)") } + [embed("page", "p-\(height).html")] + (0 ..< 10).map { words("post-\($0)") }
        windowed.applyItems(items, isBusy: false)
        let collection = windowed.collectionView
        for offset in stride(from: 0, to: collection.contentSize.height, by: 400) { collection.contentOffset.y = offset; collection.layoutIfNeeded() }
        windowed.scrollController.detachFromBottomForUserScroll()
        (collection as? AnchoredCollectionView)?.isDetachedFromBottom = true
        // The page's message begins above the screen's middle: its text and the page are both in sight.
        collection.scrollToItem(at: IndexPath(item: 10, section: 0), at: .top, animated: false)
        collection.layoutIfNeeded()
        collection.contentOffset.y += CGFloat(above)
        collection.layoutIfNeeded()
        // As the end of the reader's own drag leaves it.
        (collection as? AnchoredCollectionView)?.captureDetachedAnchor()
        let view = try #require(views(windowed).first)
        let seen = try await positions(of: view, for: 3)
        #expect(view.accessibilityValue == "running", "\(view.accessibilityValue ?? "nil")")
        #expect(abs(view.bounds.height - CGFloat(height) - LivePageLayout.footerHeight) < 2, "\(view.bounds.height)")
        #expect(spread(seen) < 1, "the page moved by \(spread(seen)) pt while it took its height: \(runs(seen))")
    }

    @Test func atTheEndTheChatStaysAtTheEnd() async throws {
        let windowed = harness("live-page-end", pages: ["end.html": Self.page(480)])
        defer { windowed.window.isHidden = true }
        windowed.applyItems((0 ..< 8).map { words("pre-\($0)") } + [embed("page", "end.html"), words("last", 2)], isBusy: false)
        let collection = windowed.collectionView
        let bottom = { max(0, collection.contentSize.height - collection.bounds.height + collection.adjustedContentInset.bottom) }
        for _ in 0 ..< 4 { collection.contentOffset.y = bottom(); collection.layoutIfNeeded() }
        try await Task.sleep(for: .seconds(3))
        let view = try #require(views(windowed).first)
        #expect(view.accessibilityValue == "running")
        #expect(abs(view.bounds.height - 480 - LivePageLayout.footerHeight) < 2)
        #expect(abs(collection.contentOffset.y - bottom()) < 2, "\(collection.contentOffset.y) of \(bottom())")
    }

    /// As a rotation or a pane's edge does: the same page runs on, at its new width.
    @Test func thePageRunsOnWhenItsColumnGetsWider() async throws {
        let windowed = harness("live-page-wider", pages: ["w.html": Self.page(200)])
        defer { windowed.window.isHidden = true }
        windowed.applyItems([words("pre", 4), embed("page", "w.html"), words("post", 4)], isBusy: false)
        let collection = windowed.collectionView
        try await Task.sleep(for: .seconds(2))
        let view = try #require(views(windowed).first)
        let web = try #require(timelineAllViews(in: view).first { $0 is WKWebView })
        let before = web.bounds.width
        for width in stride(from: collection.bounds.width, through: collection.bounds.width + 300, by: 60) {
            collection.frame.size.width = width
            collection.collectionViewLayout.invalidateLayout()
            collection.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
        }
        try await Task.sleep(for: .seconds(1))
        let after = try #require(views(windowed).first)
        #expect(after.accessibilityValue == "running")
        #expect(web.window != nil && web.bounds.width > before + 100, "\(before) became \(web.bounds.width)")
        #expect(timelineAllViews(in: after).contains { $0 === web })
    }

    /// A divider dragged there and back, in many steps: the page is as tall as it needs, and the words around it stay.
    /// The one of 0 is as tall as it is wide.
    @Test(arguments: [0, 150, 390, 500])
    func aDraggedWidthLeavesThePageAndItsWordsWhole(_ height: Int) async throws {
        let windowed = harness("live-page-drag-\(height)", pages: [
            "d-\(height).html": height > 0 ? Self.page(height) : "<!doctype html><body style=\"margin:0\"><div style=\"aspect-ratio:1;background:teal\"></div>",
        ])
        defer { windowed.window.isHidden = true }
        windowed.applyItems([embed("page", "d-\(height).html"), words("post", 4)], isBusy: false)
        let collection = windowed.collectionView
        try await Task.sleep(for: .seconds(2))
        let start = collection.bounds.width

        func sizes() throws -> (row: CGFloat, page: CGFloat, words: [CGFloat]) {
            let view = try #require(views(windowed).first)
            let cell = try #require(collection.cellForItem(at: IndexPath(item: 0, section: 0)))
            let words = timelineAllViews(in: cell.contentView).compactMap { $0 as? UITextView }.filter { !$0.text.isEmpty }.map(\.bounds.height)
            return (cell.bounds.height, view.bounds.height, words)
        }
        func drag(to width: CGFloat) async throws {
            let from = collection.bounds.width
            for step in 1 ... 15 {
                collection.frame.size.width = from + (width - from) * CGFloat(step) / 15
                collection.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(step.isMultiple(of: 5) ? 180 : 16))
            }
            try await Task.sleep(for: .seconds(1))
        }

        func needed() throws -> CGFloat {
            (height > 0 ? CGFloat(height) : try #require(views(windowed).first).bounds.width.rounded(.up)) + LivePageLayout.footerHeight
        }

        let before = try sizes()
        let first = try needed()
        #expect(before.words.count == 2 && abs(before.page - first) < 2, "\(before)")
        for width in [start - 90, start, start - 40, start] {
            try await drag(to: width)
            let now = try sizes()
            let next = try needed()
            #expect(abs(now.page - next) < 2, "\(width): the page is \(now.page)")
            #expect(abs(now.row - now.page - (before.row - before.page)) < 1, "\(width): the row is \(now.row) for a page of \(now.page), was \(before.row)")
            #expect(now.words.count == 2 && zip(now.words, before.words).allSatisfy { abs($0 - $1) < 1 }, "\(width): the words are \(now.words)")
        }
    }

    private struct Asking: LivePageSubject {
        let message: String
        var page: LivePageID { LivePageID(app: "long-\(message.count)", session: "c", server: "s") }
        var title: String { "Maps" }
        var icon: IconRole { .entityMcpServer }
        var size: MarkdownEmbedSize? { nil }
        func currentRevision() async -> Int? { nil }
        func makeHost() async throws -> LivePageHost {
            throw LivePageQuestion(title: "Show views of “Maps” in your chats?", message: message, isAllowed: { false }, allow: {})
        }
    }

    /// A view that asks, in a scroll view as wide as `width` says.
    private func asking(_ message: String, height: CGFloat) -> (window: UIWindow, scroll: UIScrollView, view: LivePageView, width: NSLayoutConstraint) {
        LivePageView.pages = LivePageCenter(timing: .init(rest: .milliseconds(20), parkedFor: .seconds(5)))
        let window = makeSceneWindow()
        window.isHidden = false
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 60, width: 760, height: height))
        scroll.contentInsetAdjustmentBehavior = .never
        window.addSubview(scroll)
        let view = LivePageView()
        scroll.addSubview(view)
        let width = view.widthAnchor.constraint(equalToConstant: 360)
        NSLayoutConstraint.activate([
            width, view.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor), view.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            view.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor), view.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
        ])
        view.apply(Asking(message: message), name: "Maps", open: nil, isWriting: false, themeID: .dark, preferredDisplayWidth: 360)
        return (window, scroll, view, width)
    }

    @Test func aQuestionIsAsWideAsItsRowAgain() async throws {
        let asked = asking(String(repeating: "tiles.example.org, ", count: 30), height: 700)
        defer { asked.window.isHidden = true }
        try await Task.sleep(for: .milliseconds(300))
        #expect(asked.view.accessibilityValue == "asking")
        for width: CGFloat in [712, 338, 712] {
            asked.width.constant = width
            asked.window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
            asked.window.layoutIfNeeded()
            let label = try #require(timelineAllViews(in: asked.view).compactMap { $0 as? UILabel }.first { $0.text?.contains("tiles.example.org") == true })
            #expect(abs(label.bounds.width - (width - 32)) < 1, "the words are \(label.bounds.width) wide in \(width)")
            #expect(label.bounds.height >= label.sizeThatFits(CGSize(width: label.bounds.width, height: .infinity)).height - 1)
            for name in ["livePage.retry", "livePage.notNow"] {
                let button = try #require(timelineAllViews(in: asked.view).first { $0.accessibilityIdentifier == name })
                #expect(asked.view.bounds.contains(button.convert(button.bounds, to: asked.view)), "\(name) is out of the row at \(width)")
            }
        }
    }

    /// One longer than the chat is high: its buttons in sight for a second are enough, wherever it stands.
    @Test func aLongQuestionCanBeAnswered() async throws {
        let asked = asking(String(repeating: "tiles.example.org, ", count: 60), height: 260)
        defer { asked.window.isHidden = true }
        try await Task.sleep(for: .milliseconds(300))
        asked.window.layoutIfNeeded()
        let show = try #require(timelineAllViews(in: asked.view).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "livePage.retry" })
        #expect(asked.view.bounds.height > 400)
        try await Task.sleep(for: .milliseconds(1500))
        #expect(!show.isEnabled, "its buttons aren't in sight")
        let buttons = show.convert(show.bounds, to: asked.scroll)
        #expect(buttons.minY > 260)
        // With what follows the question in sight too, as at a chat's end.
        asked.scroll.contentOffset.y = asked.scroll.contentSize.height - 260
        try await Task.sleep(for: .milliseconds(500))
        #expect(!show.isEnabled, "not at once")
        try await Task.sleep(for: .milliseconds(1000))
        #expect(show.isEnabled)
    }

    /// Older history comes in above while the reader is at a running page: it runs on where it is.
    @Test func olderRowsAboveLeaveTheRunningPageInPlace() async throws {
        let windowed = harness("live-page-older", pages: ["o.html": Self.page(300)])
        defer { windowed.window.isHidden = true }
        let now = [embed("page", "o.html")] + (0 ..< 10).map { words("post-\($0)") }
        windowed.applyItems([words("pre", 2)] + now, isBusy: false)
        let collection = windowed.collectionView
        windowed.scrollController.detachFromBottomForUserScroll()
        (collection as? AnchoredCollectionView)?.isDetachedFromBottom = true
        collection.contentOffset.y = -collection.adjustedContentInset.top
        collection.layoutIfNeeded()
        try await Task.sleep(for: .seconds(2))
        (collection as? AnchoredCollectionView)?.captureDetachedAnchor()
        let view = try #require(views(windowed).first)
        #expect(view.accessibilityValue == "running")
        let web = try #require(timelineAllViews(in: view).first { $0 is WKWebView })
        let place = web.convert(CGPoint.zero, to: nil).y
        windowed.applyItems((0 ..< 30).map { words("older-\($0)") } + [words("pre", 2)] + now, isBusy: false)
        try await Task.sleep(for: .seconds(1))
        #expect(web.window != nil && abs(web.convert(CGPoint.zero, to: nil).y - place) < 1, "\(place) became \(web.convert(CGPoint.zero, to: nil).y)")
        #expect(views(windowed).first?.accessibilityValue == "running")
    }

    /// A page's text field at the chat's end: it stands over the keyboard, and stays there while the chat goes on.
    @Test func theFieldOneTypesInStaysInSight() async throws {
        let windowed = harness("live-page-field", pages: ["f.html": Self.page(420)])
        defer { windowed.window.isHidden = true }
        let before = (0 ..< 6).map { words("pre-\($0)") } + [embed("page", "f.html")]
        windowed.applyItems(before, isBusy: false)
        let collection = windowed.collectionView
        for _ in 0 ..< 4 {
            collection.contentOffset.y = max(0, collection.contentSize.height - collection.bounds.height + collection.adjustedContentInset.bottom)
            collection.layoutIfNeeded()
        }
        try await Task.sleep(for: .seconds(2))
        let view = try #require(views(windowed).first)
        let web = try #require(timelineAllViews(in: view).compactMap { $0 as? WKWebView }.first)
        let host = try #require(web.navigationDelegate as? LivePageHost)
        let field = { web.convert(CGRect(x: 0, y: 360, width: 100, height: 40), to: nil) }
        let top = windowed.window.bounds.height - 336
        // As the chat does over the keyboard.
        collection.frame.size.height = top - collection.frame.minY
        host.onEvent?(.field(top: 360, bottom: 400))
        NotificationCenter.default.post(name: UIResponder.keyboardDidShowNotification, object: nil, userInfo: [
            UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: top, width: windowed.window.bounds.width, height: 336),
        ])
        try await Task.sleep(for: .milliseconds(200))
        #expect(field().maxY <= top, "\(field()) under the keyboard at \(top)")
        let place = field().minY
        for count in [2, 8, 20] {
            windowed.applyItems(before + [words("answer", count)], isBusy: true, streamingID: "answer")
            try await Task.sleep(for: .milliseconds(200))
            #expect(abs(field().minY - place) < 1, "\(place) became \(field().minY)")
        }
        host.onEvent?(.noField)
        try await Task.sleep(for: .milliseconds(300))
        #expect(abs(field().minY - place) < 1)
    }

    /// Four views of one server ask four times; one yes is enough.
    @Test func aYesAnswersTheSameQuestionOfOthers() async throws {
        final class Consent { var isGiven = false }
        struct Asks: LivePageSubject {
            let id: String
            let consent: Consent
            var page: LivePageID { LivePageID(app: id, session: "c", server: "s") }
            var title: String { "Maps" }
            var icon: IconRole { .entityMcpServer }
            var size: MarkdownEmbedSize? { nil }
            func currentRevision() async -> Int? { nil }
            func makeHost() async throws -> LivePageHost {
                guard consent.isGiven else {
                    throw LivePageQuestion(title: "Show?", message: "It gets words.", isAllowed: { consent.isGiven }, allow: { consent.isGiven = true })
                }
                return LivePageHost(content: LivePageContent(html: "<p>x</p>", context: .entryOnly(filePath: nil)), title: title)
            }
        }
        LivePageView.pages = LivePageCenter(timing: .init(rest: .milliseconds(20), parkedFor: .seconds(5)))
        let window = makeSceneWindow()
        defer { window.isHidden = true }
        window.isHidden = false
        let consent = Consent()
        let both = (0 ..< 2).map { index in
            let view = LivePageView()
            window.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: window.leadingAnchor, constant: 10), view.widthAnchor.constraint(equalToConstant: 360),
                view.topAnchor.constraint(equalTo: window.topAnchor, constant: CGFloat(80 + index * 330)),
            ])
            view.apply(Asks(id: "a\(index)", consent: consent), name: "Maps", open: nil, isWriting: false, themeID: .dark, preferredDisplayWidth: 360)
            return view
        }
        try await Task.sleep(for: .milliseconds(300))
        let buttons = both.compactMap { view in timelineAllViews(in: view).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "livePage.retry" } }
        #expect(both.map(\.accessibilityValue) == ["asking", "asking"])
        // Not at once: a finger may be on its way to what stood there.
        #expect(buttons.map(\.isEnabled) == [false, false] && !consent.isGiven)
        try await Task.sleep(for: .seconds(2))
        #expect(buttons.map(\.isEnabled) == [true, true])
        buttons.first?.sendActions(for: .primaryActionTriggered)
        #expect(consent.isGiven)
        try await Task.sleep(for: .milliseconds(500))
        #expect(!both.map(\.accessibilityValue).contains("asking"), "\(both.map(\.accessibilityValue))")
    }

    @Test func aPageWaitsForItsMessageToBeComplete() async throws {
        let windowed = harness("live-page-stream", pages: ["s.html": Self.page(200)])
        defer { windowed.window.isHidden = true }
        let before = (0 ..< 4).map { words("pre-\($0)") }
        windowed.applyItems(before + [embed("page", "s.html")], isBusy: true, streamingID: "page")
        windowed.collectionView.scrollToItem(at: IndexPath(item: 4, section: 0), at: .bottom, animated: false)
        try await Task.sleep(for: .seconds(1))
        let writing = try #require(views(windowed).first)
        #expect(writing.accessibilityValue == "writing")
        windowed.applyItems(before + [embed("page", "s.html")], isBusy: false)
        try await Task.sleep(for: .seconds(2))
        let done = try #require(views(windowed).first)
        #expect(done.accessibilityValue == "running")
    }

    @Test func manyPagesRunOneAtATimeAndKeepTheirSize() async throws {
        let pages = Dictionary(uniqueKeysWithValues: (0 ..< 8).map { ("m\($0).html", Self.page(180 + $0 * 20)) })
        let windowed = harness("live-page-many", pages: pages)
        defer { windowed.window.isHidden = true }
        windowed.applyItems((0 ..< 8).flatMap { [embed("page-\($0)", "m\($0).html"), words("between-\($0)", 4)] }, isBusy: false)
        let collection = windowed.collectionView
        windowed.scrollController.detachFromBottomForUserScroll()
        (collection as? AnchoredCollectionView)?.isDetachedFromBottom = true
        var most = 0
        for index in 0 ..< 8 {
            collection.scrollToItem(at: IndexPath(item: index * 2, section: 0), at: .centeredVertically, animated: false)
            collection.layoutIfNeeded()
            for step in 0 ..< 60 {
                try await Task.sleep(for: .milliseconds(100))
                most = max(most, NativeMarkdownPageView.pages.runningPages.count)
                if step > 5, views(windowed).contains(where: { $0.accessibilityValue == "running" && $0.page?.path == "m\(index).html" }) { break }
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        #expect(most == 1)
        let size = collection.contentSize.height
        // Once around again: every page is known now, and nothing changes its size.
        for index in (0 ..< 8).reversed() {
            collection.scrollToItem(at: IndexPath(item: index * 2, section: 0), at: .centeredVertically, animated: false)
            collection.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(500))
        }
        #expect(abs(collection.contentSize.height - size) < 1, "\(size) became \(collection.contentSize.height)")
    }

    @Test func aPageThatIsNotThereSaysSoAndIsNotAskedForAgain() async throws {
        let windowed = harness("live-page-gone", pages: [:])
        defer { windowed.window.isHidden = true }
        windowed.applyItems([words("a", 2), embed("page", "gone.html")], isBusy: false)
        try await Task.sleep(for: .seconds(2))
        let view = try #require(views(windowed).first)
        #expect(view.accessibilityValue == "failed")
        #expect(timelineAllLabels(in: view).contains { $0.text == "The page isn\u{2019}t there." && timelineViewIsVisible($0) })
        #expect(NativeMarkdownPageView.pages.runningPages.isEmpty)
    }
}
