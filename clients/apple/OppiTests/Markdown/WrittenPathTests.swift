import Foundation
import Testing
import UIKit
@testable import Oppi

/// Paths in code spans: which are paths, and how they draw.
/// What a tap opens is `AppOpenerTests`, "Paths in code spans".
@Suite("Written paths")
@MainActor
struct WrittenPathTests {
    private struct Table: Decodable {
        struct Case: Decodable {
            let written: String
            let path: String?
            let lines: [Int]?
        }
        /// A whole message and the paths it names.
        struct Message: Decodable {
            let text: String
            let paths: [String]
        }
        /// The folders a message names near one of its paths.
        struct Near: Decodable {
            let text: String
            let code: String
            let folders: [String]
        }
        let cases: [Case]
        let messages: [Message]
        let near: [Near]
    }

    /// A server that says nothing of many paths, so each is drawn as a file by its form.
    private let byForm: NamedPaths = {
        let names = NamedPaths(cache: TimelineCache(rootURL: .temporaryDirectory.appending(path: "written-paths-\(UUID().uuidString)")))
        names.server = { _ in NamedPaths.Server(asksMany: false) { _, _, _ in [] } }
        return names
    }()

    private func looks(in text: String) -> PathLooks { PathLooks(in: text, names: byForm) }

    /// The plugin's tests hold Pi Roam's own reading to the same table.
    @Test func aCodeSpanIsAPathExactlyWhenPiRoamSaysSo() throws {
        let table = try JSONDecoder().decode(Table.self, from: ProtocolFixtures.data("path-mentions.json"))
        #expect(table.cases.count > 60)
        for item in table.cases {
            let read = WrittenPath(item.written)
            #expect(read?.path == item.path, "\(item.written)")
            #expect(read?.lineAnchor.map { [$0.range.lowerBound, $0.range.upperBound] } == item.lines, "\(item.written)")
        }
        #expect(WrittenPath(String(repeating: "a", count: 4_094) + ".md") == nil)
    }

    @Test func aPathIsLookedForInTheFoldersNamedNearIt() throws {
        let table = try JSONDecoder().decode(Table.self, from: ProtocolFixtures.data("path-mentions.json"))
        #expect(!table.near.isEmpty)
        for item in table.near { #expect(NearFolders(in: item.text).folders(near: item.code) == item.folders, "\(item.text)") }
    }

    /// The plugin finds the same in a message, before it opens a file outside a chat's folders.
    @Test func aMessageLinksThePathsItNames() throws {
        let table = try JSONDecoder().decode(Table.self, from: ProtocolFixtures.data("path-mentions.json"))
        #expect(table.messages.count > 10)
        for message in table.messages {
            let segments = looks(in: message.text).applied(
                to: FlatSegment.build(from: parseCommonMark(message.text), themeID: .dark, serverID: "server-a", workspaceID: "w1")
            )
            var paths: [String] = []
            for segment in segments {
                switch segment {
                case .text(let text):
                    paths += references(in: NSAttributedString(text)).map(\.target)
                case .table(let headers, let rows, _):
                    for cell in headers + rows.flatMap({ $0 }) {
                        for case .link(_, let destination?) in cell {
                            paths += [URL(string: destination).flatMap(ResourceReferenceURL.parse)?.target ?? destination]
                        }
                    }
                default: break
                }
            }
            #expect(paths == message.paths, "\(message.text)")
        }
    }

    // MARK: - Drawing

    private func text(_ markdown: String, workspaceID: String? = "w1", sourceDirectory: String? = nil) throws -> NSAttributedString {
        let segments = looks(in: markdown).applied(to: FlatSegment.build(
            from: parseCommonMark(markdown), themeID: .dark,
            serverID: "server-a", workspaceID: workspaceID, sessionID: "chat", sourceDirectory: sourceDirectory
        ))
        guard case .text(let text)? = segments.first else { throw CocoaError(.coderInvalidValue) }
        return NSAttributedString(text)
    }

    private func references(in text: NSAttributedString) -> [ResourceReference] {
        var found: [ResourceReference] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            if let url = value as? URL, let reference = ResourceReferenceURL.parse(url) { found.append(reference) }
        }
        return found
    }

    /// Code's font and ground with a link's colour, the written words, and one reference that keeps its folder's slash.
    @Test func aPathLooksLikeCodeThatCanBeTapped() throws {
        let palette = ThemeID.dark.palette
        let drawn = try text("See `src/app.ts:12`, not `origin/main`.")
        let path = (drawn.string as NSString).range(of: "src/app.ts:12")
        let attributes = drawn.attributes(at: path.location, effectiveRange: nil)
        #expect(attributes[.font] as? UIFont == AppFont.messageInlineCode)
        #expect(attributes[.backgroundColor] as? UIColor == palette.ui.bgHighlight)
        #expect(attributes[.foregroundColor] as? UIColor == palette.ui.mdLink)
        #expect(attributes[.underlineStyle] == nil)
        let code = (drawn.string as NSString).range(of: "origin/main")
        #expect(drawn.attribute(.foregroundColor, at: code.location, effectiveRange: nil) as? UIColor == palette.ui.mdCode)

        let reference = try #require(references(in: drawn).first)
        #expect(references(in: drawn).count == 1)
        #expect(reference.fileCandidatePath == "src/app.ts")
        #expect(reference.lineAnchor == SourceLineAnchor(startLine: 12, endLine: 12))
        #expect(reference.isWrittenPath)
        #expect(ResourceReferenceURL.make(reference).flatMap(ResourceReferenceURL.parse) == reference)
    }

    @Test(arguments: [
        ("docs/", nil, "docs/", ResourceReferenceKind.workspaceFile),
        ("./docs/", nil, "docs/", .workspaceFile),
        ("../other/plan.md", nil, "../other/plan.md", .workspaceFile),
        ("~/notes/", nil, "~/notes/", .hostFile),
        ("/full/path/plan.md", nil, "/full/path/plan.md", .hostFile),
        ("src\\a.ts", nil, "src\\a.ts", .workspaceFile),
        ("C:/work/a.md", nil, "C:/work/a.md", .workspaceFile),
        ("./x.md", "docs/deep", "docs/deep/x.md", .workspaceFile),
        ("../x.md", "docs/deep", "docs/x.md", .workspaceFile),
        ("src/x.ts", "docs/deep", "src/x.ts", .workspaceFile),
        ("x.md", "/Users/ann/notes", "/Users/ann/notes/x.md", .hostFile),
    ] as [(String, String?, String, ResourceReferenceKind)])
    func aPathReadsItsPlaceAsAWikiLinkDoes(
        written: String, folder: String?, candidate: String, kind: ResourceReferenceKind
    ) throws {
        let reference = try #require(references(in: try text("`\(written)`", sourceDirectory: folder)).first)
        #expect(reference.fileCandidatePath == candidate)
        #expect(reference.kind == kind)
    }

    /// Code blocks, a link's own words, and a text without a server to open anything on stay as they are.
    @Test func whatIsNoPathOfTheChatStaysCode() throws {
        #expect(references(in: try text("a `b.md`", workspaceID: nil)).isEmpty)
        let link = try text("[`src/app.ts`](https://example.com)")
        #expect(references(in: link).isEmpty)
        #expect(link.string == "src/app.ts")
        #expect(FlatSegment.build(from: parseCommonMark("```\nsrc/app.ts\n```"), themeID: .dark, workspaceID: "w1").contains {
            if case .codeBlock(_, let code) = $0 { return code.contains("src/app.ts") }
            return false
        })
        // A second pass over blocks that were prepared ahead changes nothing.
        let once = MarkdownWikiLinkRewriter.rewrite(blocks: parseCommonMark("`a.md`"), workspaceID: "w1", sourceDirectory: nil)
        #expect(MarkdownWikiLinkRewriter.rewrite(blocks: once, workspaceID: "w1", sourceDirectory: nil) == once)
    }

    /// A person's message: its paths are links from its own chat, all else as typed.
    @Test func aPersonsMessageLinksItsPathsAlone() throws {
        let origin = MarkdownResourceAccess.Identity(serverID: "server-a", workspaceID: "w1", sessionID: "chat")
        let message = "Read `docs/a.md` and [[b.md]]."
        let pieces = looks(in: message).applied(to: FlatSegment.renderMarkdownPieces(
            message, defaultTextColor: .label, palette: ThemeID.dark.palette, linkingPathsFrom: origin
        ))
        guard case .attributed(let drawn)? = pieces.first else { Issue.record("no text"); return }
        #expect(references(in: drawn).map(\.fileCandidatePath) == ["docs/a.md"])
        #expect(drawn.string.contains("[[b.md]]"))

        let row = UserTimelineRowContentView(configuration: UserTimelineRowConfiguration(
            text: "Read `docs/a.md`", images: [], canFork: false, onFork: nil, origin: origin
        ))
        var url: URL?
        drawn.enumerateAttribute(.link, in: NSRange(location: 0, length: drawn.length)) { value, _, _ in url = url ?? value as? URL }
        guard case .resourceReference(let reference)? = row.textLinkDelegate.classifyLink(try #require(url)) else {
            Issue.record("the row opens no path")
            return
        }
        #expect(reference.sourceSessionID == "chat")
        #expect(reference.isWrittenPath)
    }

    // MARK: - Icons

    private func icons(in text: NSAttributedString) -> [(index: Int, icon: FileIconAttachment)] {
        var found: [(Int, FileIconAttachment)] = []
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            if let icon = value as? FileIconAttachment { found.append((range.location, icon)) }
        }
        return found
    }

    /// Every file and folder leads with the icon Files has for it, path and wiki link alike; a link that may name a
    /// session has none.
    @Test(arguments: [
        ("`src/app.ts`", "src/app.ts"), ("[[src/app.ts]]", "src/app.ts"), ("`docs/`", "docs/"), ("[[docs/|the docs]]", "docs/"),
        ("`~`", "~/"), ("[[notes.md|notes]]", "notes.md"), ("`/usr/local/bin`", "bin"), ("| a |\n|-|\n| `src/app.ts` |", "src/app.ts"),
    ])
    func aFileLeadsWithItsIconFromFiles(markdown: String, path: String) throws {
        let palette = ThemeID.dark.palette
        let segments = looks(in: markdown).applied(
            to: FlatSegment.build(from: parseCommonMark(markdown), themeID: .dark, serverID: "server-a", workspaceID: "w1")
        )
        let drawn: NSAttributedString
        switch segments.first {
        case .text(let text)?: drawn = NSAttributedString(text)
        case .table(_, let rows, _)?:
            let cell = NSMutableAttributedString()
            TableInlineText.appendCell(rows[0][0], to: cell, fonts: .current, isHeader: false, colors: .init(
                text: palette.ui.fg, link: palette.ui.mdLink, code: palette.ui.mdCode, codeBackground: palette.ui.bgHighlight, palette: palette
            ), paragraph: .default)
            drawn = cell
        default: throw CocoaError(.coderInvalidValue)
        }
        let icon = try #require(icons(in: drawn).first)
        #expect(icons(in: drawn).count == 1)
        #expect(icon.index == 0)
        let expected = try #require(FileIconAttachment(icon: .forPath(path), capHeight: AppFont.messageBody.capHeight))
        #expect(icon.icon.image === expected.image)
        #expect(icon.icon.bounds == expected.bounds)
        #expect(drawn.attribute(.link, at: 0, effectiveRange: nil) == nil)
        #expect(drawn.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
            == drawn.attribute(.paragraphStyle, at: 2, effectiveRange: nil) as? NSParagraphStyle)
    }

    @Test func aLinkThatMayNameASessionHasNoIcon() throws {
        #expect(icons(in: try text("[[0199aa00-0000-7000-8000-000000000001]]")).isEmpty)
        #expect(FileIcon.forPath("docs/") == .folder)
    }

    /// The icon is decoration: words copied, quoted and spoken are the written ones.
    @Test func anIconIsInNoCopiedQuotedOrSpokenText() throws {
        let view = BaselineSafeTextView(usingTextLayoutManager: true)
        view.attributedText = try text("See `src/app.ts` and [[docs/a.md|the guide]].")
        #expect(icons(in: view.attributedText).count == 2)
        let all = NSRange(location: 0, length: view.attributedText.length)
        #expect(view.attributedText.words(in: all) == "See src/app.ts and the guide.")
        #expect(ReviewCommentSelectionTextViewSupport.selectedText(in: view, range: all) == "See src/app.ts and the guide.")
        #expect(!view.usesSpokenLines)
        #expect(view.accessibilityLabel?.contains("\u{FFFC}") != true)

        view.selectedRange = all
        view.copy(nil)
        #expect(UIPasteboard.general.string == "See src/app.ts and the guide.")
        let row = VerticalPanPassthroughTextView()
        row.attributedText = view.attributedText
        row.selectedRange = NSRange(location: 4, length: 12)
        row.copy(nil)
        #expect(UIPasteboard.general.string == "src/app.ts")
    }

    /// At every width, the icon's line is the one its name starts on.
    @Test func anIconNeverStaysBehindAtALinesEnd() throws {
        for markdown in ["Some words before `src/app.ts` and after", "Some words before [[src/app.ts]] and after"] {
            let drawn = try text(markdown)
            let icon = try #require(icons(in: drawn).first)
            var wrapped = false
            for width in stride(from: 90.0, through: 320.0, by: 3) {
                let view = BaselineSafeTextView(usingTextLayoutManager: true)
                view.textContainerInset = .zero
                view.textContainer.lineFragmentPadding = 0
                view.frame = CGRect(x: 0, y: 0, width: width, height: 1_000)
                view.attributedText = drawn
                view.layoutIfNeeded()
                func top(_ index: Int) throws -> CGFloat {
                    let start = try #require(view.position(from: view.beginningOfDocument, offset: index))
                    let end = try #require(view.position(from: start, offset: 1))
                    return view.firstRect(for: try #require(view.textRange(from: start, to: end))).midY
                }
                let (before, first) = (try top(icon.index), try top(icon.index + 2))
                #expect(abs(before - first) < 8, "\(markdown) at \(width)")
                if try top(icon.index - 3) < before - 8 { wrapped = true }
            }
            #expect(wrapped, "no width put the name on a line of its own")
        }
    }

    /// The reader's text size takes the icon with it.
    @Test func anIconScalesWithTheText() throws {
        let small = try #require(FileIconAttachment(icon: .forPath("a.ts"), capHeight: 12))
        let large = try #require(small.scaled(by: 2))
        #expect(abs(large.bounds.height - 2 * small.bounds.height) <= 2)
        #expect(small == FileIconAttachment(icon: .forPath("a.ts"), capHeight: 12))
        #expect(small != large)
    }

    /// A streamed line whose icons did not change grows at its end: what stands is neither built nor laid out again.
    @Test func aStreamedTickKeepsTheIconsThatStand() throws {
        let source = AssistantMarkdownSegmentSource()
        let access = MarkdownResourceAccess(identity: .init(serverID: "server-a", workspaceID: "w1", sessionID: "chat"))
        func tick(_ content: String) {
            _ = source.buildSegments(.make(content: content, isStreaming: true, themeID: .dark, resourceAccess: access))
        }
        tick("Look at `src/app.ts` and `docs/` n")
        tick("Look at `src/app.ts` and `docs/` no")
        let edit = try #require(source.lastStreamingTextEdit)
        #expect(edit.unchangedUTF16Length == edit.previousUTF16Length)
    }
}
