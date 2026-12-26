import Foundation
import Testing
import UIKit
@testable import Oppi

/// Only a path its server found is a file in a chat, whenever the answer comes, and no answer moves what is read.
@Suite("Named paths", .serialized)
@MainActor
struct NamedPathsTests {
    /// A server with some files, which counts what it is asked.
    @MainActor private final class Files {
        var kinds: [String: String]
        var asked: [[NamedPaths.Question]] = []
        var isAway = false
        init(_ kinds: [String: String]) { self.kinds = kinds }

        var server: NamedPaths.Server {
            NamedPaths.Server(asksMany: true) { questions, _, _ in
                if self.isAway { throw URLError(.notConnectedToInternet) }
                self.asked.append(questions)
                return questions.map { self.kinds[$0.path] ?? "none" }
            }
        }
    }

    private let cache = TimelineCache(rootURL: .temporaryDirectory.appending(path: "named-paths-\(UUID().uuidString)"))

    private func names(_ files: Files) -> NamedPaths {
        let names = NamedPaths(cache: cache)
        names.server = { _ in files.server }
        return names
    }

    private func draw(_ text: String, _ names: NamedPaths, isReader: Bool = false) throws -> NSAttributedString {
        let segments = PathLooks(in: text, isReader: isReader, names: names).applied(to: FlatSegment.build(
            from: parseCommonMark(text), themeID: .dark, serverID: "server-a", workspaceID: "w1", sessionID: "chat"
        ))
        guard case .text(let drawn)? = segments.first else { throw CocoaError(.coderInvalidValue) }
        return NSAttributedString(drawn)
    }

    /// The words that are links, and those that lead with an icon.
    private func links(_ text: NSAttributedString) -> [String] {
        var found: [String] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard value != nil else { return }
            let icon = range.location > 1 ? text.attribute(.attachment, at: range.location - 2, effectiveRange: nil) as? FileIconAttachment : nil
            found.append((icon?.path?.look.hasIcon == true ? "◆" : "") + (text.string as NSString).substring(with: range))
        }
        return found
    }

    private func entry(_ text: String, _ paths: [String: String]?) -> ConversationEntryView {
        ConversationEntryView(
            id: 1, kind: "pi.assistant",
            model: [["role": "assistant", "content": [["type": "text", "text": .string(text)]]]], paths: paths
        )
    }

    private static let message = "`JSON.stringify` in `src/app.ts:12` sends `/server/info`; `gone.ts:20` is gone and `docs/` stays."

    /// What came with a message is known when it is drawn: nothing is asked, and a row looks as it will stay.
    @Test func aMessageThatBringsItsAnswersIsDrawnRightAtOnce() async throws {
        let files = Files([:])
        let names = names(files)
        names.learn(
            from: [entry(Self.message, ["src/app.ts": "file", "docs/": "directory"])],
            serverID: "server-a", workspaceID: "w1", sessionID: "chat"
        )
        let drawn = try draw(Self.message, names)
        #expect(links(drawn) == ["◆src/app.ts:12", "◆docs/"])
        let code = (drawn.string as NSString).range(of: "JSON.stringify").location
        #expect(drawn.attribute(.foregroundColor, at: code, effectiveRange: nil) as? UIColor == ThemeID.dark.palette.ui.mdCode)
        try await Task.sleep(for: .milliseconds(50))
        #expect(files.asked.isEmpty)
    }

    @Test func aFrameOfTheStreamBringsThem() throws {
        struct Fixture: Decodable { let messages: [String: JSONValue] }
        let fixture = try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data("conversation-stream.json"))
        let frame = try JSONDecoder().decode(
            ConversationStreamServerMessage.self, from: JSONEncoder().encode(try #require(fixture.messages["server.update_paths"]))
        )
        let names = names(Files([:]))
        names.learn(from: frame.entries, serverID: "server-a", workspaceID: "w1", sessionID: "chat")
        #expect(links(try draw(try #require(frame.entries.first?.saidTexts.first), names)) == ["◆README.md:2", "◆docs/", "◆~/Documents/plan.md"])
    }

    /// Nobody said anything yet: plain code, as wide as code that was never a path. A later answer adds links alone.
    @Test func aLateAnswerMovesNothing() async throws {
        let files = Files(["src/app.ts": "file", "docs/": "directory", "src/views/a-long-name-that-wraps.ts": "file"])
        let names = names(files)
        let message = Self.message + " And `src/views/a-long-name-that-wraps.ts` is found late.\n\n- See `src/app.ts`"
        let drawn = try draw(message, names)
        #expect(links(drawn).isEmpty)
        // The same words outside any project are code and nothing else.
        guard case .text(let code)? = FlatSegment.build(from: parseCommonMark(message), themeID: .dark).first else { return }
        #expect(drawn.words(in: NSRange(location: 0, length: drawn.length)) == NSAttributedString(code).string)

        let host = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 2_000))
        func show(_ text: NSAttributedString, width: CGFloat) -> BaselineSafeTextView {
            let view = BaselineSafeTextView(usingTextLayoutManager: true)
            view.textContainerInset = .zero
            view.textContainer.lineFragmentPadding = 0
            view.isScrollingOnlyForSizing = true
            view.frame = CGRect(x: 0, y: 0, width: width, height: 1_000)
            view.attributedText = text
            host.addSubview(view)
            view.fitHeight(toWidth: width)
            view.layoutIfNeeded()
            return view
        }
        /// Where each letter is.
        func places(_ view: BaselineSafeTextView) -> [CGRect] {
            var places: [CGRect] = []
            for index in 0 ..< view.textStorage.length where (view.textStorage.string as NSString).character(at: index) < 0x7F {
                guard let start = view.position(from: view.beginningOfDocument, offset: index),
                      let end = view.position(from: start, offset: 1), let range = view.textRange(from: start, to: end) else { continue }
                places.append(view.firstRect(for: range))
            }
            return places
        }
        let views = stride(from: 150.0, through: 380.0, by: 23).map { ($0, show(drawn, width: $0), show(NSAttributedString(code), width: $0)) }
        let before = views.map { places($0.1) }
        for (width, view, plain) in views { #expect(abs(view.intrinsicContentSize.height - plain.intrinsicContentSize.height) < 1, "\(width): \(view.intrinsicContentSize.height) for \(plain.intrinsicContentSize.height)") }
        views[0].1.selectedRange = NSRange(location: 3, length: 5)

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { !files.asked.isEmpty && names.look(Self.reference("docs/")) == .directory })
        host.linkPathsBelow(by: names.look)
        for ((width, view, _), old) in zip(views, before) {
            #expect(links(view.attributedText) == ["src/app.ts:12", "docs/", "src/views/a-long-name-that-wraps.ts", "src/app.ts"])
            let height = view.intrinsicContentSize.height
            view.fitHeight(toWidth: width)
            #expect(view.intrinsicContentSize.height == height)
            let now = places(view)
            #expect(now.count == old.count)
            #expect(zip(now, old).allSatisfy { abs($0.minX - $1.minX) < 0.5 && abs($0.minY - $1.minY) < 0.5 }, "\(width)")
        }
        #expect(views[0].1.selectedRange == NSRange(location: 3, length: 5), "what was selected stays so")

        // Drawn again while the chat is open, it keeps its room; opened anew it has its icons.
        #expect(links(try draw(message, names)) == ["src/app.ts:12", "docs/", "src/views/a-long-name-that-wraps.ts", "src/app.ts"])
        // A reader of the same text is laid out for itself, each time it is opened.
        #expect(links(try draw(message, names, isReader: true)).first == "◆src/app.ts:12")
        names.opened(sessionID: "chat")
        #expect(links(try draw(message, names)).first == "◆src/app.ts:12")
    }

    private static func reference(_ path: String) -> ResourceReference {
        ResourceReference(
            target: path, sourceServerID: "server-a", workspaceID: "w1", sourceSessionID: "chat", fileCandidatePath: path, isWrittenPath: true
        )
    }

    /// Each path is asked for once while the chat is open. What wasn't there is asked again for a new message, in another
    /// folder, or once the chat is opened again; and what a lost connection left open, once it is back.
    @Test func aPathIsAskedForOnce() async throws {
        let files = Files(["a.ts": "file"])
        let names = names(files)
        func settled(_ count: Int) async -> Bool {
            try? await Task.sleep(for: .milliseconds(60))
            return files.asked.count == count
        }
        for _ in 0 ..< 3 { _ = try draw("`a.ts` and `b.ts`", names) }
        #expect(await settled(1))
        _ = try draw("Again `b.ts` and `a.ts`", names)
        #expect(await settled(1))
        // Another message names a folder near it.
        _ = try draw("`lib/` has `b.ts`", names)
        #expect(await settled(2))
        #expect(files.asked[1].contains(.init(path: "b.ts", near: ["lib/"])))

        // A new message came whose paths the server had no time for.
        files.kinds["b.ts"] = "file"
        names.learn(from: [entry("Made `b.ts`.", nil)], serverID: "server-a", workspaceID: "w1", sessionID: "chat")
        _ = try draw("Made `b.ts`.", names)
        #expect(await settled(3))
        #expect(names.look(Self.reference("b.ts")) == .file)

        names.opened(sessionID: "chat")
        #expect(names.look(Self.reference("b.ts")) == .file, "it stands until it is answered anew")
        files.isAway = true
        files.kinds["b.ts"] = nil
        _ = try draw("Made `b.ts`.", names)
        #expect(await settled(3))
        files.isAway = false
        names.connected(to: "server-a")
        #expect(await settled(4))
        #expect(names.look(Self.reference("b.ts")) == .plain)

        // The next run of the app has them before it asks.
        let next = self.names(files)
        await next.load(serverID: "server-a", workspaceID: "w1", sessionID: "chat")
        #expect(next.look(Self.reference("a.ts")) == .file)
        #expect(await cache.loadNamedPaths(sessionId: "chat", serverId: "server-b") == nil)
    }

    /// Until a server said what it can: one that isn't remembered as a Pi Roam draws by form from the first frame, also
    /// while it can't be reached. On a Pi Roam that is code.
    @Test(arguments: [false, true])
    func aServerThatSaidNothingYet(hasPlaces: Bool) throws {
        let names = NamedPaths(cache: cache)
        names.hasPlaces = { _ in hasPlaces }
        let expected = hasPlaces ? [] : ["◆src/a.ts", "◆docs/"]
        #expect(links(try draw("`src/a.ts` and `docs/`", names)) == expected, "not connected")
        names.server = { _ in NamedPaths.Server(asksMany: nil) { _, _, _ in [] } }
        #expect(links(try draw("`src/a.ts` or `docs/`", names)) == expected, "connected, and silent")
    }

    /// What a failed request left open is asked with the next path, however many wait.
    @Test func aFailedRequestStopsNothing() async throws {
        let files = Files(["last.ts": "file"])
        let names = names(files)
        files.isAway = true
        _ = try draw((0 ..< 250).map { "`part-\($0).ts`" }.joined(separator: " "), names)
        try await Task.sleep(for: .milliseconds(60))
        #expect(files.asked.isEmpty)
        files.isAway = false
        _ = try draw("`last.ts`", names)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { names.look(Self.reference("last.ts")) == .file })
        #expect(Set(files.asked.flatMap { $0 }.map(\.path)).count == 251)
    }

    /// A table gets its links in place too, in either of its two ways to draw.
    @Test(arguments: [300.0, 900.0])
    func aTableKeepsItsSizes(width: CGFloat) async throws {
        let files = Files(["src/app.ts": "file"])
        let names = names(files)
        let text = "| File | What |\n|-|-|\n| `src/app.ts` | starts the app and everything that is in it, one after the other |\n| `gone/start.ts` | did it before |"
        let segments = PathLooks(in: text, names: names).applied(to: FlatSegment.build(
            from: parseCommonMark(text), themeID: .dark, serverID: "server-a", workspaceID: "w1", sessionID: "chat"
        ))
        guard case .table(let headers, let rows, let alignments)? = segments.first else { Issue.record("no table"); return }
        let host = UIView(frame: CGRect(x: 0, y: 0, width: width, height: 600))
        let table = NativeTableBlockView()
        table.frame = host.bounds
        host.addSubview(table)
        table.apply(headers: headers, rows: rows, alignments: alignments, palette: ThemeID.dark.palette)
        table.layoutIfNeeded()
        let height = table.intrinsicContentSize.height
        #expect(timelineRenderedTableCells(in: table).flatMap(links).isEmpty)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { names.look(Self.reference("src/app.ts")) == .file })
        host.linkPathsBelow(by: names.look)
        table.layoutIfNeeded()
        #expect(timelineRenderedTableCells(in: table).flatMap(links) == ["src/app.ts"])
        #expect(table.intrinsicContentSize.height == height)
    }

    /// In the chat itself: answers that come while somebody reads further up, or at the end, move no row, and a row that
    /// comes back into sight is as high as it was.
    @Test(arguments: [true, false])
    func answersMoveNoRowOfTheTimeline(atTheEnd: Bool) async throws {
        let files = Files(["src/app.ts": "file"])
        let chat = "named-paths-\(UUID().uuidString)"
        let names = NamedPaths.shared
        let server = names.server
        names.server = { $0 == "server-a" ? files.server : nil }
        defer { names.server = server }
        files.isAway = true

        let harness = makeWindowedTimelineHarness(sessionId: chat)
        defer { hideTestWindow(harness.window) }
        for index in 0 ..< 30 { files.kinds["src/part-\(index).ts"] = "file" }
        let items = (0 ..< 30).map { index in
            ChatItem.assistantMessage(
                id: "m\(index)",
                text: String(repeating: "Read `src/part-\(index).ts:4`, not `Array.from` or `gone-\(index).ts`, then `src/app.ts`. ", count: 1 + index % 4),
                timestamp: Date()
            )
        }
        let timeline = harness.collectionView
        harness.coordinator.apply(configuration: makeTimelineConfiguration(
            items: items, sessionId: chat, reducer: harness.reducer, toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore, toolSegmentStore: harness.toolSegmentStore, connection: harness.connection,
            scrollController: harness.scrollController, audioPlayer: harness.audioPlayer, serverId: "server-a"
        ), to: timeline)
        func show(_ row: Int, _ position: UICollectionView.ScrollPosition) {
            timeline.scrollToItem(at: IndexPath(item: row, section: 0), at: position, animated: false)
            settleTimelineLayout(timeline, passes: 3)
        }
        // Each is laid out once, from the end up.
        for row in (0 ..< 30).reversed() { show(row, .top) }
        show(atTheEnd ? 29 : 12, atTheEnd ? .bottom : .top)
        func frames() -> [CGRect] { (0 ..< 30).compactMap { timeline.layoutAttributesForItem(at: IndexPath(item: $0, section: 0))?.frame } }
        let (before, offset) = (frames(), timeline.contentOffset)
        #expect(timeline.visibleCells.flatMap { timelineAllTextViews(in: $0) }.flatMap { links($0.attributedText) }.isEmpty)

        files.isAway = false
        names.connected(to: "server-a")
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            timeline.visibleCells.flatMap { timelineAllTextViews(in: $0) }.flatMap { links($0.attributedText) }.contains("src/app.ts")
        })
        settleTimelineLayout(timeline, passes: 3)
        #expect(frames() == before)
        #expect(timeline.contentOffset == offset)
        for row in (0 ..< 30).reversed() { show(row, .top) }
        #expect(frames() == before, "a row that comes back is as high as it was")
        let shown = timeline.visibleCells.flatMap { timelineAllTextViews(in: $0) }.flatMap { links($0.attributedText) }
        #expect(!shown.isEmpty && shown.allSatisfy { !$0.hasPrefix("◆") && !$0.contains("gone") })
    }
}
