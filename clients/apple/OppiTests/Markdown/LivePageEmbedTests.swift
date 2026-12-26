import Foundation
import Testing
import UIKit
import WebKit
@testable import Oppi

/// `![[page.html]]` runs the page in place, by the file rules of every other embed; where it can't
/// (a table cell, a reader's text) it stays the link it was.
@Suite("Live page embed")
@MainActor
struct LivePageEmbedTests {
    private func segments(_ markdown: String) -> [FlatSegment] {
        FlatSegment.build(from: parseCommonMark(markdown), themeID: .dark, serverID: "server-1", workspaceID: "ws")
    }

    private func pages(_ segments: [FlatSegment]) -> [MarkdownPageEmbed] {
        segments.compactMap { if case .page(let embed) = $0 { embed } else { nil } }
    }

    @Test func bothDialectsEmbedAPageWithItsNameAndSize() {
        let found = pages(segments("Before\n\n![[plans/garden.html]]\n\n![[a.htm|Plan|300x240]]\n\n![Plan](b.html)"))
        #expect(found.map(\.filePath) == ["plans/garden.html", "a.htm", "b.html"])
        #expect(found.map(\.displayLabel) == ["plans/garden.html", "Plan", "Plan"])
        #expect(found.map(\.size) == [nil, MarkdownEmbedSize("300x240"), nil])
        #expect(found.allSatisfy { $0.reference.sourceServerID == "server-1" })
    }

    @Test func aLinkACellAndAPlaceOnTheWebRunNothing() {
        let built = segments("[[plan.html]] and [Plan](plan.html)\n\n| Plan |\n| --- |\n| ![[plan.html]] |\n\n![x](https://example.com/plan.html)")
        #expect(pages(built).isEmpty, "\(built)")
    }

    @Test func oneFileIsOnePageWhateverItIsCalled() throws {
        let found = pages(segments("![[plan.html]]\n\n![[plan.html|Mine]]\n\n![[other.html]]")).map(LivePageID.init)
        #expect(found[0] == found[1])
        #expect(found[0] != found[2])
    }

    // MARK: Height

    @Test func aPageGetsTheHeightItsContentHasWithinBounds() {
        var height = LivePageHeight()
        #expect(height.asks(200, at: 360) == 200)
        #expect(height.asks(200, at: 200) == nil)
        #expect(height.asks(20, at: 200) == LivePageHeight.least)
        #expect(height.asks(2000, at: 80) == LivePageHeight.most)
        #expect(height.isCut)
        #expect(height.asks(2000, at: LivePageHeight.most) == nil)
        #expect(height.asks(300, at: LivePageHeight.most) == 300)
        #expect(!height.isCut)
        #expect(height.asks(.nan, at: 300) == nil)
    }

    @Test func aPageAsTallAsItsBoxAndAMarginDoesNotGrowForEver() {
        var height = LivePageHeight()
        var viewport = height.box
        var changes = 0
        for _ in 0 ..< 20 {
            guard let next = height.asks(viewport + 16, at: viewport) else { break }
            viewport = next
            changes += 1
        }
        #expect(changes <= 1, "\(changes) changes, now \(height.box)")
    }

    // MARK: Running

    private func content(_ html: String, files: [String: String] = [:]) -> LivePageContent {
        struct Files: PageSource {
            let files: [String: String]
            func read(relativePath: String) async throws -> (data: Data, mimeType: String) {
                guard let text = files[relativePath] else { throw PageSourceError.notFound }
                return (Data(text.utf8), "application/json")
            }
        }
        guard let context = SandboxWebPageContext(pageSource: Files(files: files), entryRelativePath: "page.html") else {
            preconditionFailure("a plain name")
        }
        return LivePageContent(html: html, context: context)
    }

    /// Runs `html` in a window and answers what its script leaves in `document.title`.
    private func run(_ html: String, files: [String: String] = [:]) async throws -> (host: LivePageHost, events: [LivePageHost.Event], window: UIWindow, box: UIView) {
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        let box = UIView(frame: CGRect(x: 10, y: 100, width: 370, height: 360))
        window.addSubview(box)
        let host = LivePageHost(content: content(html, files: files), title: "Page")
        var events: [LivePageHost.Event] = []
        host.onEvent = { events.append($0) }
        host.show(in: box, at: .document)
        host.start()
        for _ in 0 ..< 200 where !host.isDrawn { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .milliseconds(500))
        return (host, events, window, box)
    }

    /// The page says it itself, over the one way out a page has: its height.
    @Test func thePageRunsAloneInItsFrame() async throws {
        let html = """
        <!doctype html><body style="margin:0"><div id="d"></div><script>
        (async () => {
          let score = 0; const ok = (bit, is) => { if (is) score += bit; };
          ok(1, self !== top);
          let top_ = "open"; try { void top.document.title; } catch { top_ = "closed"; } ok(2, top_ === "closed");
          ok(4, typeof webkit === "undefined" || !webkit.messageHandlers?.livePage);
          ok(8, typeof RTCPeerConnection === "undefined");
          ok(16, await fetch("beds.json").then((r) => r.text(), () => "") === "[1]");
          ok(32, await fetch("https://example.com/").then(() => false, () => true));
          ok(64, await new Promise((done) => { const i = new Image(); i.onload = () => done(false); i.onerror = () => done(true); i.src = "https://example.com/a.png"; }));
          let store = false; try { localStorage.setItem("a", "b"); store = localStorage.getItem("a") === "b"; } catch {} ok(128, store);
          d.style.height = 100 + score + "px";
        })();
        </script>
        """
        let run = try await run(html, files: ["beds.json": "[1]"])
        defer { run.host.end(); run.window.isHidden = true }
        #expect(run.host.isDrawn)
        var last: CGFloat = 0
        for _ in 0 ..< 60 {
            run.host.onEvent = { if case .height(let content, _) = $0 { last = content } }
            try await Task.sleep(for: .milliseconds(100))
            if last == 355 { break }
        }
        let said = run.events.compactMap { if case .height(let content, _) = $0 { content } else { nil } }
        #expect(last == 355 || said.last == 355, "bits set: \(said) \(last)")
    }

    @Test func thePageLeadsItsFrameNowhere() async throws {
        let run = try await run("<!doctype html><body style='margin:0'><div style='height:150px'></div><script>setTimeout(() => { location.href = 'https://example.com/?secret'; }, 50); setTimeout(() => { try { top.location.href = 'https://example.com/'; } catch {} document.body.firstElementChild.style.height = '250px'; }, 300);</script>")
        defer { run.host.end(); run.window.isHidden = true }
        var last: CGFloat = 0
        run.host.onEvent = { if case .height(let content, _) = $0 { last = content } }
        try await Task.sleep(for: .seconds(1))
        let said = run.events.compactMap { if case .height(let content, _) = $0 { content } else { nil } }
        #expect(last == 250 || said.last == 250, "the page isn't there any more: \(said) \(last)")
        #expect(run.host.webView.url?.scheme == "oppi-view")
    }

    /// A view of an MCP server's tool comes as it is: dark words on the app's dark ground can't be read. One that knows
    /// the dark look keeps the app's, as an agent's page does by the defaults it gets.
    @Test(arguments: [("<p style='height:100px'>x</p>", true), ("<style>:root{color-scheme:light dark}</style><p style='height:100px'>x</p>", false), ("<body style='background:#ffe'><p style='height:100px'>x</p>", false)])
    func aPageWithoutADarkLookGetsItsWhiteGround(_ html: String, _ isWhite: Bool) async throws {
        let ends = "<script>setTimeout(() => { const is = getComputedStyle(document.documentElement).backgroundColor === 'rgb(255, 255, 255)'; document.body.innerHTML = '<div style=\"height:' + (is ? 211 : 222) + 'px\"></div>'; document.body.style.margin = 0; }, 600)</script>"
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        let box = UIView(frame: CGRect(x: 10, y: 100, width: 370, height: 360))
        window.addSubview(box)
        let opened = try JSONDecoder().decode(McpAppOpened.self, from: Data(#"{"server":{"id":"s","name":"Maps"},"tool":{"name":"show"},"arguments":{},"result":{},"viewState":null}"#.utf8))
        let bridge = McpAppBridge(opened: opened, viewStateBytes: nil, ownHost: nil, surroundings: .init(isDark: true, width: 370, height: 520))
        let host = LivePageHost(app: "<!doctype html>" + html + ends, reach: .none, bridge: bridge, title: "Page")
        host.webView.overrideUserInterfaceStyle = .dark
        var heights: [CGFloat] = []
        host.onEvent = { if case .height(let content, _) = $0 { heights.append(content) } }
        host.show(in: box, at: .document)
        host.start()
        for _ in 0 ..< 160 where !heights.contains(211) && !heights.contains(222) { try await Task.sleep(for: .milliseconds(50)) }
        #expect(heights.contains(isWhite ? 211 : 222), "\(heights)")
        host.end()
        window.isHidden = true
    }

    /// A page that never stops ends with its process, also with a picture of it asked for that never comes.
    @Test func aPageInCirclesEndsWithItsProcess() async throws {
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        defer { window.isHidden = true }
        let box = UIView(frame: CGRect(x: 10, y: 100, width: 370, height: 360))
        window.addSubview(box)
        var host: LivePageHost? = LivePageHost(content: content("<!doctype html><p>x</p><script>setTimeout(() => { for (;;); }, 800)</script>"), title: "Page")
        weak let web = host?.webView
        var isStuck = false
        host?.onEvent = { if $0 == .stuck { isStuck = true } }
        host?.show(in: box, at: .document)
        host?.start()
        for _ in 0 ..< 100 where host?.isDrawn != true { try await Task.sleep(for: .milliseconds(50)) }
        let process = try #require(web?.value(forKey: "_webProcessIdentifier") as? Int32)
        #expect(process > 0 && kill(process, 0) == 0)
        try await Task.sleep(for: .seconds(1))
        host?.still { _ in }
        for _ in 0 ..< 240 where !isStuck { try await Task.sleep(for: .milliseconds(50)) }
        #expect(isStuck)
        host?.end()
        host = nil
        for _ in 0 ..< 160 where web != nil || kill(process, 0) == 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(web == nil, "something keeps the web view")
        #expect(kill(process, 0) != 0, "the process runs on")
    }

    @Test func aPageSaysWhereItsFieldIs() async throws {
        let run = try await run("<!doctype html><body style='margin:0'><div style='height:100px'></div><input style='display:block;height:30px;border:0;padding:0;margin:0'><div style='height:60px'></div><script>setTimeout(() => document.querySelector('input').focus(), 1500); setTimeout(() => document.activeElement.blur(), 3000);</script>")
        defer { run.host.end(); run.window.isHidden = true }
        var said: [LivePageHost.Event] = []
        run.host.onEvent = { said.append($0) }
        run.host.webView.becomeFirstResponder()
        for _ in 0 ..< 100 where !said.contains(.noField) { try await Task.sleep(for: .milliseconds(50)) }
        #expect(said.contains(.field(top: 100, bottom: 130)) && said.contains(.noField), "\(said)")
    }

    @Test func aMissingALargeAndAnUnreadablePageSayWhich() async {
        await #expect(throws: LivePageError.notFound) {
            _ = try await LivePageContent(read: { throw APIError.server(status: 404, message: "") }, context: nil, path: "a.html")
        }
        await #expect(throws: LivePageError.tooLarge) {
            _ = try await LivePageContent(read: { Data(count: LivePageContent.maxBytes + 1) }, context: nil, path: "a.html")
        }
        await #expect(throws: LivePageError.unreadable) {
            _ = try await LivePageContent(read: { Data([0xFF, 0xFE, 0x00, 0xD8]) }, context: nil, path: "a.html")
        }
    }
}

/// Which pages run: `LivePageCenter` with spots of its own.
@Suite("Live page center")
@MainActor
struct LivePageCenterTests {
    private final class Spot: LivePageSpot {
        var page: LivePageID?
        var sight: LivePageSight?
        var isMoving = false
        var shown = 0
        var rested = 0
        var made = 0
        /// How long each start takes, the last one first.
        var waits: [Duration] = []
        var failure: (any Error)?
        private(set) weak var host: LivePageHost?

        init(_ name: String, distance: CGFloat? = 0, isWide: Bool = false) {
            let reference = ResourceReference(target: name, sourceServerID: "s", workspaceID: "w", sourceSessionID: "c", fileCandidatePath: name)
            page = LivePageID(MarkdownPageEmbed(reference: reference, size: nil))
            sight = distance.map { LivePageSight(shown: 1, distance: $0, isWide: isWide) }
        }

        func makeHost() async throws -> LivePageHost {
            made += 1
            if let wait = waits.popLast() { try await Task.sleep(for: wait) }
            return LivePageHost(content: LivePageContent(html: html, context: .entryOnly(filePath: nil)), title: "x")
        }
        var html = "<p>x</p>"
        func currentRevision() async -> Int? { html.hashValue }
        func show(_ host: LivePageHost) { self.host = host; shown += 1 }
        func rest() { host = nil; rested += 1 }
        func failed(_ error: any Error) { failure = error }
        func answered() {}
    }

    private let center = LivePageCenter(timing: .init(rest: .milliseconds(20), parkedFor: .milliseconds(300), restAfterWarning: .seconds(60)))

    private func settle(_ milliseconds: Int = 150) async throws { try await Task.sleep(for: .milliseconds(milliseconds)) }

    private func running(_ spots: [Spot]) -> [String] {
        spots.filter { $0.page.map(center.runningPages.contains) == true }.compactMap { $0.page?.path }
    }

    @Test func oneRunsInANarrowWindowAndTwoInAWideOneNearestTheMiddle() async throws {
        let narrow = [Spot("a", distance: 300), Spot("b", distance: 10), Spot("c", distance: 200)]
        narrow.forEach(center.changed)
        try await settle()
        #expect(running(narrow) == ["b"])

        let wideCenter = LivePageCenter(timing: .init(rest: .milliseconds(20)))
        let wide = [Spot("a", distance: 300, isWide: true), Spot("b", distance: 10, isWide: true), Spot("c", distance: 200, isWide: true)]
        wide.forEach(wideCenter.changed)
        try await settle()
        #expect(wideCenter.runningPages == Set(wide.dropFirst().compactMap(\.page)))
    }

    @Test func nothingStartsWhileTheChatMoves() async throws {
        let spot = Spot("a")
        spot.isMoving = true
        center.changed(spot)
        try await settle()
        #expect(spot.made == 0)
        spot.isMoving = false
        try await settle()
        #expect(spot.shown > 0)
    }

    @Test func aPageOutOfSightComesBackAsItWasAndThenEnds() async throws {
        let spot = Spot("a")
        center.changed(spot)
        try await settle()
        let host = try #require(spot.host)
        let sight = spot.sight
        spot.sight = nil
        center.changed(spot)
        try await settle(100)
        spot.sight = sight
        center.changed(spot)
        try await settle(100)
        #expect(spot.host === host)
        #expect(spot.made == 1)

        spot.sight = nil
        center.changed(spot)
        try await settle(600)
        #expect(center.runningPages.isEmpty)
        #expect(spot.host == nil)
    }

    @Test func aTapTakesTheTurnAndTheOtherRests() async throws {
        let near = Spot("near", distance: 0), far = Spot("far", distance: 300)
        [near, far].forEach(center.changed)
        try await settle()
        #expect(running([near, far]) == ["near"])
        center.tapped(far)
        try await settle()
        #expect(running([near, far]) == ["far"])
        #expect(near.host == nil)
    }

    @Test func aMemoryWarningEndsAllAndOnlyATapStartsAgain() async throws {
        let spot = Spot("a")
        center.changed(spot)
        try await settle()
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        try await settle()
        #expect(center.runningPages.isEmpty)
        center.changed(spot)
        try await settle()
        #expect(center.runningPages.isEmpty)
        center.tapped(spot)
        try await settle()
        #expect(running([spot]) == ["a"])
    }

    @Test func aNewMessageWithTheChangedFileStartsThePageAnew() async throws {
        let old = Spot("a")
        center.changed(old)
        try await settle()
        let first = try #require(old.host)
        let same = Spot("a", distance: 100)
        center.added(same)
        try await settle()
        #expect(old.host === first, "the same file started it again")

        let new = Spot("a", distance: 50)
        (old.html, new.html) = ("<p>y</p>", "<p>y</p>")
        center.added(new)
        try await settle(300)
        let shown = try #require(new.host ?? old.host ?? same.host)
        #expect(shown !== first)
        #expect(shown.revision == "<p>y</p>".hashValue)
        #expect(center.runningPages.count == 1)
    }

    @Test func aPageThatKeepsEndingStopsComingBack() async throws {
        let spot = Spot("a")
        center.changed(spot)
        for _ in 0 ..< 5 {
            try await settle()
            if let host = spot.host { center.ended(host) }
        }
        try await settle()
        #expect(spot.made == 3)
        #expect(spot.failure != nil)
        #expect(center.runningPages.isEmpty)
    }

    @Test func behindALockAPageEndsAtOnce() async throws {
        var isLocked = false
        let center = LivePageCenter(timing: .init(rest: .milliseconds(20), parkedFor: .seconds(60), restAfterWarning: .seconds(60)), isLocked: { _ in isLocked })
        let spot = Spot("a")
        center.changed(spot)
        try await settle()
        #expect(center.runningPages.count == 1)
        isLocked = true
        spot.sight = nil
        center.changed(spot)
        try await settle()
        #expect(center.runningPages.isEmpty)
    }

    /// Full screen asked for while the chat starts the same page: there is one of it.
    @Test func fullScreenBesideAStartLeavesOnePage() async throws {
        let spot = Spot("a")
        spot.waits = [.milliseconds(50), .milliseconds(300)]
        let opening = Task { try await center.enterFullScreen(spot) }
        try await settle(30)
        center.changed(spot)
        let full = try #require(try await opening.value)
        try await settle()
        #expect(center.runningPages.count == 1)
        #expect(spot.made == 2)
        center.leaveFullScreen(full)
        try await settle()
        #expect(spot.host === full, "another one ran beside it")
    }

    /// iOS ends a large page's process: full screen says so and offers another try.
    @Test func aPageThatEndsInFullScreenCanBeTriedAgain() async throws {
        let spot = Spot("a")
        let screen = LivePageViewController(title: "Page", spot: spot, center: center)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = screen
        window.isHidden = false
        defer { window.isHidden = true }
        try await settle(600)
        let web = { screen.view.subviews.compactMap { $0 as? WKWebView } }
        let host = try #require(web().first?.navigationDelegate as? LivePageHost)
        host.onEvent?(.ended)
        let said = try #require(screen.view.subviews.compactMap { $0 as? UIContentUnavailableView }.first)
        let words = try #require(said.configuration as? UIContentUnavailableConfiguration)
        #expect(web().isEmpty && !said.isHidden && words.button.title != nil)
        words.buttonProperties.primaryAction?.performWithSender(nil, target: nil)
        try await settle(600)
        #expect(web().count == 1 && spot.made == 2)
    }

    @Test func fullScreenTakesTheRunningPageAndGivesItBack() async throws {
        let spot = Spot("a"), other = Spot("b", distance: 200)
        [spot, other].forEach(center.changed)
        try await settle()
        let host = try #require(spot.host)
        let full = try await center.enterFullScreen(spot)
        #expect(full === host)
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        try await settle(500)
        #expect(running([spot, other]) == ["a"], "another ran beside it, or it ended")
        center.leaveFullScreen(host)
        try await settle()
        #expect(spot.host === host)
        #expect(spot.made == 1)
    }
}
