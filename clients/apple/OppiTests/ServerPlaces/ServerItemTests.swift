import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// An item open on screen over a scripted server: what draws it, and how it follows the server.
@Suite("Server item screen", .serialized)
@MainActor
struct ServerItemTests {
    private static let serverId = "sha256:places"

    private struct Fixture {
        let root: AppRootEnvironment
        let places: ScriptedPlaces
        let screen: ServerItemViewController
        let window: UIWindow
        let scope: TestURLProtocol.RouteScope
        /// The file's text by `rev`, and the reads of it.
        let files: OSAllocatedUnfairLock<[String: String]>
        let reads: OSAllocatedUnfairLock<[String]>

        @MainActor var viewer: FileViewerViewController? { screen.content as? FileViewerViewController }
        @MainActor var markdown: NativeFullScreenMarkdownBody? { viewer?.reader?.installedBodyView as? NativeFullScreenMarkdownBody }

        @MainActor func item(_ json: String) throws { try places.set(ServerPlaces.itemEntry, "i", json) }

        @MainActor func file(_ rev: String, _ text: String, name: String = "Plan.md", title: String = "Plan") throws {
            files.withLock { $0[rev] = text }
            try item(#"{"title":"\#(title)","show":"file","name":"\#(name)","rev":"\#(rev)","bytes":\#(text.utf8.count)}"#)
        }

        @MainActor func end() {
            hideTestWindow(window)
            window.rootViewController = nil
            scope.end()
        }
    }

    private func eventually(_ predicate: () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(10), predicate)
    }

    private func open() async throws -> Fixture {
        let files = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
        let reads = OSAllocatedUnfairLock<[String]>(initialState: [])
        let scope = TestURLProtocol.routeScope { try Self.answer($0, files: files, reads: reads) }
        let root = try await makeTestAppRoot(readyServerId: Self.serverId, apiClient: makeTestURLProtocolClient())
        let connection = try #require(root.coordinator.connection(for: Self.serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        let places = ScriptedPlaces(on: connection)
        let screen = ServerItemViewController(itemId: "i", title: "Plan", in: ServerPlaceNavTarget(serverId: Self.serverId, placeId: "p"), root: root)
        let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first))
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: screen)
        return Fixture(root: root, places: places, screen: screen, window: window, scope: scope, files: files, reads: reads)
    }

    /// The server's side, off the main actor: the item's file at the `rev` it is asked for.
    private nonisolated static func answer(
        _ request: URLRequest, files: OSAllocatedUnfairLock<[String: String]>, reads: OSAllocatedUnfairLock<[String]>
    ) throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let rev = query.first { $0.name == "rev" }?.value ?? ""
        guard url.path == "/items/i/content", let text = files.withLock({ $0[rev] }) else {
            return try mockJSONResponse(status: 404, json: "{}", for: request)
        }
        reads.withLock { $0.append(rev) }
        if let status = Int(text) { return try mockJSONResponse(status: status, json: "{}", for: request) }
        return try mockJSONResponse(json: text, for: request)
    }

    private static let page = #"{"title":"Trays","show":"page","page":{"title":"Trays","sections":[{"id":"s","rows":[{"kind":"value","id":"t","label":"Tomato","value":"24"}]}]}}"#

    @Test func theServersStepDecidesWhatDrawsTheItemAndTheScreenFollowsIt() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        try fixture.file("1", "# Plan")
        fixture.window.makeKeyAndVisible()
        #expect(await eventually { fixture.viewer?.shownTextContent == "# Plan" })
        #expect(fixture.places.draws["oppi.item/i"] == ["file", "page", "dressed"])

        try fixture.item(Self.page)
        #expect(await eventually { (fixture.screen.content as? PluginScreenViewController)?.content?.sections.count == 1 })
        #expect(fixture.screen.title == "Trays")
        // The rows are this watch's: the screen that draws them watches nothing itself.
        #expect(fixture.places.watched == ["oppi.item/i"])

        try fixture.item(#"{"title":"Board","show":"dressed","path":"/at/w/p/t/i?app=oppi.mobile.thing"}"#)
        #expect(await eventually { fixture.screen.content is WebPageViewController })

        for (step, message) in [("elsewhere", "Open it on the desktop."), ("hologram", "")] {
            try fixture.item(#"{"title":"Board","show":"\#(step)","message":"\#(message)"}"#)
            #expect(await eventually {
                fixture.screen.content == nil
                    && (fixture.screen.contentUnavailableConfiguration as? UIContentUnavailableConfiguration)?.secondaryText == message
            })
        }

        try fixture.file("2", "# Back")
        #expect(await eventually { fixture.viewer?.shownTextContent == "# Back" })
    }

    /// A thing is no file in the project: its name on the comment, not a path the agent would look for.
    @Test func aCommentOnADocumentsTextGoesToTheChatItWasOpenedFromByTheDocumentsName() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        var requests: [ReviewCommentSelectionRequest] = []
        let router = ReviewCommentSelectionRouter(dispatch: { requests.append($0) })
        ReviewCommentSelectionActiveRouter.register(router, sessionId: "s-1")
        defer { ReviewCommentSelectionActiveRouter.unregister(router, sessionId: "s-1") }
        let chat = ChatRouteViewController(target: .init(serverId: Self.serverId, sessionId: "s-1", workspaceId: "p"), root: fixture.root)
        fixture.screen.navigationController?.setViewControllers([chat, fixture.screen], animated: false)
        try fixture.file("1", "Sow the beans")
        fixture.window.makeKeyAndVisible()
        func text() -> UITextView? {
            timelineAllTextViews(in: fixture.screen.view).first { timelineRenderedText(of: $0).contains("Sow the beans") }
        }
        #expect(await eventually { text() != nil })
        let view = try #require(text())
        let menu = view.delegate?.textView?(view, editMenuForTextIn: NSRange(location: 0, length: 3), suggestedActions: [])
        let comment = try #require(menu?.children.first as? UIAction)
        #expect(comment.title == "Comment")
        comment.performWithSender(nil, target: nil)
        #expect(requests.map(\.selectedText) == ["Sow"])
        #expect(requests.first?.source.sourceLabel == "Plan" && requests.first?.source.filePath == nil)
    }

    private static func document(intro: Int = 1) -> String {
        "# Plan\n\n" + (0..<intro).map { "Added line \($0).\n\n" }.joined()
            + (1...40).map { "## Part \($0)\n\nWhat happens in part \($0), over a line or two of plain words to read.\n\n" }.joined()
    }

    @Test func aNewRevisionShowsInPlaceWhereThePersonReads() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        try fixture.file("1", Self.document())
        fixture.window.makeKeyAndVisible()
        #expect(await eventually { fixture.markdown?.debugRenderedSegmentCountForTesting ?? 0 > 30 })
        let viewer = try #require(fixture.viewer)
        let reader = try #require(viewer.reader)
        let body = try #require(fixture.markdown)
        body.debugScrollItemIntoViewForTesting(20)
        func shown() -> String? {
            guard let body = fixture.markdown, let anchor = body.debugVisibleAnchorForTesting(),
                  body.debugRenderedSegmentsForTesting.indices.contains(anchor.item) else { return nil }
            if case .text(let text) = body.debugRenderedSegmentsForTesting[anchor.item] { return String(text.characters.prefix(12)) }
            return nil
        }
        let before = try #require(shown())

        // Text comes in above what is on screen, and the item gets another name with it.
        try fixture.file("2", Self.document(intro: 9), name: "Plan 2.md", title: "Plan 2")
        #expect(await eventually { viewer.shownTextContent?.contains("Added line 8.") == true && fixture.markdown !== body })
        #expect(await eventually { shown() == before }, "was at \(before), is at \(shown() ?? "nothing")")
        #expect(viewer.reader === reader && fixture.viewer === viewer)
        #expect(fixture.screen.title == "Plan 2")
        #expect(fixture.reads.withLock { $0 } == ["1", "2"])

        // Two versions at once: the second comes before the first has its place back.
        let versions = [9, 12, 15].map { Self.document(intro: $0) }
        reader.update(content: viewer.fullScreenContent(text: versions[1]), from: versions[0], to: versions[1])
        reader.update(content: viewer.fullScreenContent(text: versions[2]), from: versions[1], to: versions[2])
        #expect(await eventually { shown() == before }, "was at \(before), is at \(shown() ?? "nothing")")

        // The same version again is not read again.
        try fixture.file("2", Self.document(intro: 9), name: "Plan 2.md", title: "Plan 3")
        #expect(await eventually { fixture.screen.title == "Plan 3" })
        #expect(fixture.reads.withLock { $0 } == ["1", "2"])
    }

    /// A new version is drawn anew, which would drop both.
    @Test func selectedTextAndAnOpenFindHoldTheNextVersionBack() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        try fixture.file("1", Self.document())
        fixture.window.makeKeyAndVisible()
        #expect(await eventually { fixture.markdown?.debugRenderedSegmentCountForTesting ?? 0 > 30 })
        let viewer = try #require(fixture.viewer)
        var body = try #require(fixture.markdown)
        let selected = try #require(Self.texts(in: body).first)
        await select(selected)
        try fixture.file("2", Self.document(intro: 2))
        #expect(await eventually { fixture.reads.withLock { $0 } == ["1", "2"] })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(400)) { fixture.markdown === body })
        #expect(selected.selectedRange.length == 4)

        // Left meanwhile, the version is still to come: it is read again on the way back.
        let stack = try #require(fixture.window.rootViewController as? UINavigationController)
        stack.pushViewController(UIViewController(), animated: false)
        #expect(await eventually { fixture.places.watched.isEmpty })
        stack.popViewController(animated: false)
        // The text took its focus back with the screen, its selection with it.
        selected.selectedRange = NSRange(location: 0, length: 0)
        #expect(await eventually { viewer.shownTextContent?.contains("Added line 1.") == true && fixture.markdown !== body })

        body = try #require(fixture.markdown)
        #expect(await eventually { body.becomeFirstResponder() })
        body.presentFind()
        #expect(await eventually { body.activeFindInteraction?.isFindNavigatorVisible == true })
        try fixture.file("3", Self.document(intro: 3))
        #expect(await eventually { fixture.reads.withLock { $0.last } == "3" })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(400)) { fixture.markdown === body })
        body.activeFindInteraction?.dismissFindNavigator()
        #expect(await eventually { viewer.shownTextContent?.contains("Added line 2.") == true })
    }

    /// The texts a person can select in: a page also holds hidden ones, which take no focus.
    private static func texts(in view: UIView) -> [UITextView] {
        guard !view.isHidden, view.alpha > 0 else { return [] }
        if let text = view as? UITextView { return text.isSelectable && text.text.count > 5 ? [text] : [] }
        return view.subviews.flatMap(texts)
    }

    /// As a person's long press does.
    private func select(_ text: UITextView) async {
        #expect(await eventually { text.becomeFirstResponder() })
        text.selectedRange = NSRange(location: 0, length: 4)
    }

    /// A page is many text views, and each keeps its selection when another takes the focus.
    @Test func aVersionHeldBackSaysSoAndComesWithTheFocusGoneOrATap() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        fixture.root.coordinator.connection(for: Self.serverId)?.appEventStreamTransportState = .connected
        try fixture.file("1", Self.document())
        fixture.window.makeKeyAndVisible()
        #expect(await eventually { fixture.markdown.map { Self.texts(in: $0).count > 2 } == true })
        func notice() -> UIView? { fixture.screen.view.subviews.first { $0.accessibilityIdentifier == "serverPlace.notice" } }
        let texts = Self.texts(in: try #require(fixture.markdown))
        await select(texts[0])
        await select(texts[1])
        #expect(await eventually { notice() == nil })
        try fixture.file("2", Self.document(intro: 2))
        #expect(await eventually { notice()?.accessibilityLabel == "Newer version. Tap to show." })
        #expect(fixture.viewer?.shownTextContent?.contains("Added line 1.") == false)
        texts[1].resignFirstResponder()
        #expect(texts.prefix(2).allSatisfy { $0.selectedRange.length == 4 })
        #expect(await eventually { fixture.viewer?.shownTextContent?.contains("Added line 1.") == true && notice() == nil })

        #expect(await eventually { fixture.markdown.map { Self.texts(in: $0).count > 2 } == true })
        await select(try #require(fixture.markdown.flatMap { Self.texts(in: $0).first }))
        try fixture.file("3", Self.document(intro: 3))
        #expect(await eventually { notice() != nil })
        notice()?.perform(NSSelectorFromString("handleTap"))
        #expect(await eventually { fixture.viewer?.shownTextContent?.contains("Added line 2.") == true && notice() == nil })
    }

    @Test func aFailedReadIsTriedAgainOnlyWhenItMayPass() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        try fixture.file("1", "# Plan")
        fixture.window.makeKeyAndVisible()
        #expect(await eventually { fixture.viewer?.shownTextContent == "# Plan" })
        try fixture.file("2", "503")
        #expect(await eventually { fixture.reads.withLock { $0 } == ["1", "2"] })
        #expect(fixture.viewer?.shownTextContent == "# Plan")
        fixture.files.withLock { $0["2"] = "# Plan 2" }
        #expect(await eventually { fixture.viewer?.shownTextContent == "# Plan 2" })
        // Refused: it says so instead of asking for ever.
        try fixture.file("3", "400")
        #expect(await eventually { fixture.reads.withLock { $0.last } == "3" && fixture.viewer?.shownTextContent == nil })
        let reads = fixture.reads.withLock { $0.count }
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(2_300)) { fixture.reads.withLock { $0.count } == reads })
        try fixture.file("4", "# Plan 4")
        #expect(await eventually { fixture.viewer?.shownTextContent == "# Plan 4" })
    }

    @Test func aRefusedItemSaysItMayBeOldAndIsWatchedAgain() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        try fixture.file("1", "# Plan")
        fixture.window.makeKeyAndVisible()
        #expect(await eventually { fixture.viewer?.shownTextContent == "# Plan" })
        // Reached, so only the refusal is worth a word.
        fixture.root.coordinator.connection(for: Self.serverId)?.appEventStreamTransportState = .connected
        func notice() -> UIView? { fixture.screen.view.subviews.first { $0.accessibilityIdentifier == "serverPlace.notice" } }
        #expect(await eventually { notice() == nil })
        fixture.places.refuse(ServerPlaces.itemEntry, "i", "Reloading")
        #expect(await eventually { notice()?.accessibilityLabel?.contains("Tap to retry.") == true })
        #expect(fixture.viewer?.shownTextContent == "# Plan")
        let stack = try #require(fixture.window.rootViewController as? UINavigationController)
        stack.pushViewController(UIViewController(), animated: false)
        #expect(await eventually { fixture.places.watched.isEmpty })
        try fixture.file("2", "# Plan 2")
        stack.popViewController(animated: false)
        #expect(await eventually { fixture.viewer?.shownTextContent == "# Plan 2" && notice() == nil })
    }

    @Test func anOpenItemSaysWhenItsServerIsGoneAndWhenItIsBack() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        fixture.root.coordinator.connection(for: Self.serverId)?.appEventStreamTransportState = .connected
        try fixture.file("1", "# Plan")
        fixture.window.makeKeyAndVisible()
        #expect(await eventually { fixture.viewer?.shownTextContent == "# Plan" })
        func notice() -> String? { fixture.screen.view.subviews.first { $0.accessibilityIdentifier == "serverPlace.notice" }?.accessibilityLabel }
        #expect(await eventually { notice() == nil })
        // The app's other connections may take minutes to give up; the item's own knows at once.
        fixture.places.isDown = true
        #expect(await eventually { notice()?.contains("Showing saved data") == true })
        #expect(fixture.viewer?.shownTextContent == "# Plan")
        fixture.places.isDown = false
        #expect(await eventually { notice() == nil })
    }

    @Test func anItemOfAnArchivedProjectSaysWhereItIs() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        try fixture.places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, #"{"places":[{"id":"p","title":"Orchard"}]}"#)
        try fixture.file("1", "# Plan")
        fixture.window.makeKeyAndVisible()
        #expect(await eventually { fixture.viewer != nil })
        try fixture.places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, #"{"places":[{"id":"p","title":"Orchard","archived":true}]}"#)
        func says() -> String? { (fixture.screen.contentUnavailableConfiguration as? UIContentUnavailableConfiguration)?.text }
        #expect(await eventually { fixture.screen.content == nil && says() == "In the Archive" })
        try fixture.places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, #"{"places":[{"id":"p","title":"Orchard"}]}"#)
        #expect(await eventually { fixture.viewer?.shownTextContent == "# Plan" })
    }

    @Test func leavingEndsTheWatchAndComingBackShowsWhatChanged() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        try fixture.file("1", "# Plan")
        fixture.window.makeKeyAndVisible()
        #expect(await eventually { fixture.viewer?.shownTextContent == "# Plan" })
        let stack = try #require(fixture.window.rootViewController as? UINavigationController)
        stack.pushViewController(UIViewController(), animated: false)
        #expect(await eventually { fixture.places.watched.isEmpty })
        try fixture.file("2", "# Plan, changed")
        stack.popViewController(animated: false)
        #expect(await eventually { fixture.viewer?.shownTextContent == "# Plan, changed" })
        #expect(fixture.places.watched == ["oppi.item/i"])
    }

    @Test func aDeletedItemSaysSoAndLosingPlacesEndsIt() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        try fixture.file("1", "# Plan")
        fixture.window.makeKeyAndVisible()
        #expect(await eventually { fixture.viewer != nil })
        func says() -> String? { (fixture.screen.contentUnavailableConfiguration as? UIContentUnavailableConfiguration)?.text }
        let connection = try #require(fixture.root.coordinator.connection(for: Self.serverId))
        connection.serverCapabilities?.places = nil
        #expect(await eventually { fixture.screen.content == nil && says() == "Not Available Here" })
        connection.serverCapabilities?.places = .init(version: 2)
        #expect(await eventually { fixture.viewer != nil })
        fixture.places.end(ServerPlaces.itemEntry, "i")
        #expect(await eventually { fixture.screen.content == nil && says() == "No Longer Here" })
    }

    @Test func aPlaceInAChangedDocumentMovesWithItsLines() {
        func at(_ line: Int) -> FullScreenMarkdownViewportIntent {
            .detached(.init(segmentID: .init(kind: .text, sourceStartLine: line, occurrenceOrdinal: 0), offsetInItem: 4, absoluteOffset: 90))
        }
        let old = "a\nb\nc\nd\n"
        // Two lines came in after `a`; two lines went; the end grew.
        #expect(at(3).moved(from: old, to: "a\nx\ny\nb\nc\nd\n") == at(5))
        #expect(at(4).moved(from: old, to: "c\nd\n") == at(2))
        #expect(at(3).moved(from: old, to: "a\nb\nc\nd\ne\nf\n") == at(3))
        #expect(at(1).moved(from: old, to: "a\nx\nb\nc\nd\n") == at(1))
        // Written on both sides of it at once.
        #expect(at(2).moved(from: old, to: "x\na\nb\nc\ny\nd\nz\n") == at(3))
        #expect(at(4).moved(from: old, to: "x\nc\nd\ny\n") == at(3))
        #expect(FullScreenMarkdownViewportIntent.top.moved(from: old, to: "z\n\(old)") == .top)
    }
}
