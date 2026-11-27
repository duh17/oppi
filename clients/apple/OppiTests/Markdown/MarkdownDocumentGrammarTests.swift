import Foundation
import Testing
import UIKit
@testable import Oppi

/// One document grammar for charts, tables, maps and 3D (`dev/vega-lite-views.md`): a file shows
/// in place with `![[x]]` (Org: a file link without a description), a fence is read by its
/// language alone, and a top-level Markdown `::: {layout-ncol=N}` div lays its blocks out in N
/// columns, Quarto's way.
@Suite("Markdown document grammar")
struct MarkdownDocumentGrammarTests {
    private static let lapsChart = #"{"data": {"url": "laps.csv"}, "mark": "bar", "encoding": {"x": {"field": "lap", "type": "ordinal"}, "y": {"field": "hr", "type": "quantitative"}}}"#

    /// A workspace mount as the server spells it, and a document inside it.
    private var mount: String { "~/workspace/oppi" }
    private var mountedNote: String { (mount as NSString).expandingTildeInPath + "/dev/architecture.md" }

    private func segments(_ markdown: String, sourceDirectory: String? = nil) -> [FlatSegment] {
        FlatSegment.build(
            from: parseCommonMark(markdown),
            themeID: .dark,
            workspaceID: "ws",
            serverBaseURL: URL(string: "https://oppi.invalid"),
            sourceDirectory: sourceDirectory
        )
    }

    private func embed(_ segment: FlatSegment?) -> MarkdownDataEmbed? {
        switch segment {
        case .dataTable(.file(let embed))?, .geoJSONMap(.file(let embed))?: embed
        default: nil
        }
    }

    private func text(_ segments: [FlatSegment]) -> [String] {
        segments.compactMap { if case .text(let text) = $0 { String(text.characters) } else { nil } }
    }

    private func layout(_ segment: FlatSegment?) -> FlatSegment.Layout? {
        if case .layout(let layout)? = segment { return layout }
        return nil
    }

    /// A chat Markdown document opened from `path`, with the resource access a timeline
    /// row builds: the workspace's mount is part of the source identity.
    private func document(
        _ markdown: String,
        at path: String
    ) -> AssistantMarkdownContentView.Configuration {
        AssistantMarkdownContentView.Configuration.make(
            content: markdown,
            isStreaming: false,
            themeID: .dark,
            resourceAccess: MarkdownResourceAccess(identity: .init(workspaceID: "ws", hostMount: mount)),
            sourceFilePath: path
        )
    }

    // MARK: Embeds

    @Test func anEmbedDrawsATableOrAMapByTheFilesKind() {
        let built = segments("![[laps.csv]]\n\n![[splits.tsv|Splits]]\n\n![Route](route.geojson)\n\n![[area.topojson]]")
        #expect(built.count == 4)
        guard case .dataTable(.file(let laps))? = built.first, case .dataTable(.file(let splits)) = built[1],
              case .geoJSONMap(.file(let route)) = built[2], case .geoJSONMap(.file(let area)) = built[3] else {
            Issue.record("Expected two tables then two maps, got \(built)")
            return
        }
        #expect([laps.kind, splits.kind, route.kind, area.kind] == [.csv, .tsv, .geojson, .topojson])
        #expect([laps.filePath, splits.filePath, route.filePath, area.filePath] == ["laps.csv", "splits.tsv", "route.geojson", "area.topojson"])
        #expect(splits.displayLabel == "Splits")
    }

    @Test func anEmbedResolvesAsEveryEmbedOfItsFormDoes() {
        // A note in `notes/`: a wiki embed reads from the workspace root unless it starts `./`; a
        // Markdown embed reads from the note's folder; `~/` and `/` are the server host's.
        let built = segments("![[laps.csv]]\n\n![[./laps.csv]]\n\n![](laps.csv)\n\n![[~/runs/laps.csv]]", sourceDirectory: "notes")
        #expect(built.compactMap { embed($0)?.filePath } == ["laps.csv", "notes/laps.csv", "notes/laps.csv", "~/runs/laps.csv"])
        #expect(built.compactMap { embed($0)?.reference.kind } == [.workspaceFile, .workspaceFile, .workspaceFile, .hostFile])
    }

    @Test func aNoteOnTheHostShowsTheFilesBesideIt() throws {
        // Outside every checkout there is no workspace root to read from, so `data/laps.csv`
        // reads from the note's folder, as its chart `data.url`s do. Every embed a note shows
        // is classified once, so its pictures, players, models, tables and maps follow.
        let note = "/Users/alex/notebook/dashboards/health"
        let built = segments(
            "![[data/laps.csv]]\n\n![[data/route.geojson]]\n\n![[data/photo.png]]\n\n![[data/clip.mp4]]\n\n![[data/model.usdz]]",
            sourceDirectory: note
        )
        #expect(built.compactMap { embed($0)?.filePath } == ["\(note)/data/laps.csv", "\(note)/data/route.geojson"])
        #expect(built.compactMap { embed($0)?.reference.kind } == [.hostFile, .hostFile])
        let image = try #require(built.compactMap { segment -> URL? in
            if case .image(_, let url, _) = segment { url } else { nil }
        }.first)
        #expect(HostFileURL.parse(image) == "\(note)/data/photo.png")
        let video = try #require(built.compactMap { segment -> MarkdownVideoEmbed? in
            if case .video(let embed) = segment { embed } else { nil }
        }.first)
        #expect(video.filePath == "\(note)/data/clip.mp4")
        let model = try #require(built.compactMap { segment -> MarkdownUSDZEmbed? in
            if case .usdz(let embed) = segment { embed } else { nil }
        }.first)
        #expect(model.filePath == "\(note)/data/model.usdz")
    }

    @Test func aWikiLinkInANoteOnTheHostOpensTheFileBesideIt() throws {
        // Links go through the same classification as the embeds, so a host note's
        // `[[data/laps.csv]]` opens the file beside the note rather than a workspace path.
        let note = "/Users/alex/notebook/dashboards/health"
        let rewritten = MarkdownWikiLinkRewriter.rewrite(
            blocks: parseCommonMark("See [[data/laps.csv]]."),
            workspaceID: "ws",
            sourceDirectory: note
        )
        guard case .paragraph(let inlines) = try #require(rewritten.first),
              case .link(_, let destination) = try #require(inlines.first(where: { inline in
                  if case .link = inline { true } else { false }
              })) else {
            Issue.record("Expected a file link, got \(rewritten)")
            return
        }
        let rawDestination = try #require(destination)
        let url = try #require(URL(string: rawDestination))
        let reference = try #require(ResourceReferenceURL.parse(url))
        #expect(reference.kind == .hostFile)
        #expect(reference.fileCandidatePath == "\(note)/data/laps.csv")
    }

    @Test func aWikiEmbedInAWorkspaceReadsFromTheRootUnlessItStartsFromTheNote() {
        // A note in a workspace keeps the Obsidian rule: `![[data/laps.csv]]` reads from
        // the workspace or worktree root, and only `![[./data/laps.csv]]` reads from the
        // note's own folder.
        let built = segments("![[data/laps.csv]]\n\n![[./data/laps.csv]]", sourceDirectory: "notes")
        #expect(built.compactMap { embed($0)?.filePath } == ["data/laps.csv", "notes/data/laps.csv"])
        #expect(built.compactMap { embed($0)?.reference.kind } == [.workspaceFile, .workspaceFile])
    }

    @Test func anAbsoluteDocumentInTheWorkspaceKeepsItsRootRelativeLinks() throws {
        // A tool row hands Markdown the path its session read, which is often absolute.
        // Inside the workspace mount that is still a workspace document, so its folder is
        // workspace-relative and `dev/testing/README.md` reads from the root rather than
        // from `dev/dev/testing/README.md`.
        let config = document(
            "![[data/laps.csv]]\n\n![[./laps.csv]]\n\nSee [[dev/testing/README.md]].",
            at: mountedNote
        )
        #expect(config.sourceDirectory == "dev")
        let built = segments(config.content, sourceDirectory: config.sourceDirectory)
        #expect(built.compactMap { embed($0)?.filePath } == ["data/laps.csv", "dev/laps.csv"])
        #expect(built.compactMap { embed($0)?.reference.kind } == [.workspaceFile, .workspaceFile])

        let rewritten = MarkdownWikiLinkRewriter.rewrite(
            blocks: parseCommonMark("See [[dev/testing/README.md]]."),
            workspaceID: "ws",
            sourceDirectory: config.sourceDirectory
        )
        let reference = try #require(rewritten.compactMap { block -> ResourceReference? in
            guard case .paragraph(let inlines) = block else { return nil }
            for inline in inlines {
                if case .link(_, let destination) = inline, let destination,
                   let url = URL(string: destination) { return ResourceReferenceURL.parse(url) }
            }
            return nil
        }.first)
        #expect(reference.kind == .workspaceFile)
        #expect(reference.fileCandidatePath == "dev/testing/README.md")
    }

    @Test func aNoteUnderAServerHomeMountKeepsItsRootRelativeLinks() {
        // On a device the mount's `~` is its own sandbox home, so an absolute path the server
        // reports matches nothing: the mount's tail is what finds the workspace in it.
        let config = document("![[data/laps.csv]]", at: "/Users/alex/workspace/oppi/dev/architecture.md")
        #expect(config.sourceDirectory == "dev")
        let built = segments(config.content, sourceDirectory: config.sourceDirectory)
        #expect(built.compactMap { embed($0)?.filePath } == ["data/laps.csv"])
        #expect(built.compactMap { embed($0)?.reference.kind } == [.workspaceFile])
    }

    @Test func aDocumentOutsideEveryWorkspaceReadsBesideItself() {
        // The same row opened on a note no workspace mounts: there is no root to read
        // from, so its absolute folder stays the base of every relative embed.
        let config = document("![[data/laps.csv]]", at: "/tmp/host-note/health.md")
        #expect(config.sourceDirectory == "/tmp/host-note")
        let built = segments(config.content, sourceDirectory: config.sourceDirectory)
        #expect(built.compactMap { embed($0)?.filePath } == ["/tmp/host-note/data/laps.csv"])
        #expect(built.compactMap { embed($0)?.reference.kind } == [.hostFile])
    }

    @Test func aLinkARemoteFileAndAnEmbedInACellOrHeadingDrawNoData() {
        let built = segments(
            "[[laps.csv]]\n\n![](https://example.com/laps.csv)\n\n![[https://example.com/route.geojson]]\n\n| File |\n| --- |\n| ![[laps.csv]] |\n\n# ![[laps.csv]]"
        )
        #expect(built.allSatisfy { embed($0) == nil }, "\(built)")
        guard case .table(_, let rows, _) = built.first(where: { if case .table = $0 { true } else { false } }) else {
            Issue.record("Expected the table, got \(built)")
            return
        }
        guard case .link? = rows.first?.first?.first else {
            Issue.record("An embed in a cell is a link that opens the file: \(rows)")
            return
        }
    }

    @Test func anOrgFileLinkWithoutADescriptionShowsTheFileAndOneWithADescriptionOpensIt() throws {
        let org = """
        * Run
        [[file:laps.csv]]

        [[file:laps.csv][The laps]]

        [[file:route.geojson]]

        [[file:photo.png]]

        [[file:notes.org]]
        """
        let markdown = DocumentRenderPipeline.orgToMarkdown(org, documentPath: "runs/run.org")
        let built = segments(markdown, sourceDirectory: "runs")
        // Org file links resolve against the document's folder.
        #expect(built.compactMap { embed($0)?.filePath } == ["runs/laps.csv", "runs/route.geojson"])
        #expect(built.contains { if case .image(_, let url, _) = $0 { url.absoluteString.contains("photo.png") } else { false } })
        let shown = text(built).joined(separator: "\n")
        #expect(shown.contains("The laps"), "a described link stays a link: \(shown)")
        #expect(shown.contains("notes.org"), "a file of no embeddable kind stays a link: \(shown)")
    }

    // MARK: Fence words

    @Test func wordsAfterAFencesLanguageChangeNothing() {
        let chart = "```vega-lite id=laps\n\(Self.lapsChart)\n```"
        let built = segments([
            chart,
            "```csv src=laps.csv id=laps select=lap\nlap,note\n1,easy\n```",
            "```tsv src=splits.tsv\n```",
            "```geojson src=route.geojson\n{}\n```",
        ].joined(separator: "\n\n"))
        guard case .vegaLiteChart? = built.first else {
            Issue.record("A chart fence with words after its language is a chart: \(built)")
            return
        }
        // The fence's own rows, linked through the chart's `lap`: `src=` names no file.
        guard case .dataTable(.fence(.csv, let code)) = built[1] else {
            Issue.record("Expected the fence's own table, got \(built[1])")
            return
        }
        #expect(code == "lap,note\n1,easy")
        guard case .codeBlock = built[2], case .geoJSONMap(.fence(.geojson, let map)) = built[3] else {
            Issue.record("An empty data fence is code and a map fence draws its own text: \(built)")
            return
        }
        #expect(map == "{}")
    }

    // MARK: Layout divs

    @Test func aDivFenceLineIsReadAsPandocWritesIt() {
        #expect(MarkdownDivFence(line: ":::")?.isOpening == false)
        #expect(MarkdownDivFence(line: "::::   ")?.isOpening == false)
        #expect(MarkdownDivFence(line: "::: {layout-ncol=2}")?.layoutColumns == 2)
        #expect(MarkdownDivFence(line: ":::: {.panel layout-ncol=\"3\"} ::::")?.layoutColumns == 3)
        #expect(MarkdownDivFence(line: "::: note")?.attributes == "note")
        #expect(MarkdownDivFence(line: "::: note")?.layoutColumns == nil)
        for notOne in [":: {layout-ncol=2}", "::: two words", "::: {a {b}}", "::: {open", "a ::: {layout-ncol=2}"] {
            #expect(MarkdownDivFence(line: notOne) == nil, "\(notOne)")
        }
        for noColumns in ["::: {layout-ncol=0}", "::: {layout-ncol=two}", "::: {layout-nrow=2}"] {
            #expect(MarkdownDivFence(line: noColumns)?.layoutColumns == nil, "\(noColumns)")
        }
    }

    @Test func aLayoutDivPutsItsBlocksInColumnsAsQuartoCellsThem() throws {
        let markdown = """
        Intro.

        ::: {layout-ncol=2}
        ## Laps
        ![[laps.csv]]

        ```vega-lite
        \(Self.lapsChart)
        ```

        ::: {.note}
        Para A

        Para B
        :::

        Last.
        :::

        After.
        """
        let built = segments(markdown)
        #expect(text(built) == ["Intro.", "After."])
        let row = try #require(layout(built.count == 3 ? built[1] : nil), "\(built)")
        #expect(row.columns == 2)
        // The heading joins the table after it; the chart, the nested div and the last paragraph are a cell each.
        #expect(row.cells.count == 4)
        let first = row.cells[0].segments
        #expect(text(first) == ["Laps"])
        #expect(embed(first.last)?.filePath == "laps.csv")
        guard case .vegaLiteChart? = row.cells[1].segments.first else {
            Issue.record("Expected the chart's cell, got \(row.cells[1].segments)")
            return
        }
        #expect(text(row.cells[2].segments) == ["Para A\n\nPara B"])
        #expect(text(row.cells[3].segments) == ["Last."])
        #expect(!text(built + row.cells.flatMap(\.segments)).joined().contains(":::"), "fence lines never draw")
    }

    @Test func aFenceLineEndsTheParagraphBeforeItAndStartsTheOneAfter() throws {
        let built = segments("Before\n::: {layout-ncol=2}\nA\n\nB\n:::\nAfter")
        #expect(text(built) == ["Before", "After"])
        let row = try #require(layout(built.count == 3 ? built[1] : nil), "\(built)")
        #expect(row.cells.map { text($0.segments) } == [["A"], ["B"]])
    }

    @Test func anyOtherDivAndALayoutInsideOneDrawTheirBlocksPlainly() {
        let built = segments("::: note\nInside.\n:::\n\n::: {.callout}\n::: {layout-ncol=2}\nA\n\nB\n:::\n:::\n\n::: {layout-ncol=0}\nC\n:::")
        #expect(built.allSatisfy { layout($0) == nil }, "\(built)")
        #expect(text(built).joined(separator: "\n\n") == "Inside.\n\nA\n\nB\n\nC")
    }

    @Test func anUnclosedLayoutRunsToTheEnd() throws {
        let row = try #require(layout(segments("::: {layout-ncol=3}\nA\n\nB").first))
        #expect(row.columns == 3)
        #expect(row.cells.count == 2)
    }

    @Test func aFenceLineInCodeOrAQuoteIsNoFence() {
        let built = segments("```md\n::: {layout-ncol=2}\n```\n\n> ::: {layout-ncol=2}\n> A\n> :::")
        guard case .codeBlock(_, let code)? = built.first else {
            Issue.record("Expected the code block, got \(built)")
            return
        }
        #expect(code == "::: {layout-ncol=2}")
        #expect(built.allSatisfy { layout($0) == nil })
        #expect(!text(built).joined().contains(":::"), "a fence line in a quote is hidden")
    }

    @Test func aHeadingInACellScrollsToItsRow() {
        let markdown = "# Top\n\nProse.\n\n::: {layout-ncol=2}\n## Left\nA\n\n## Right\nB\n:::\n"
        let build = FlatSegment.buildWithSourceLineRanges(
            from: parseCommonMarkLocated(markdown), themeID: .dark, splitsAtHeadings: true
        )
        let row = build.segments.firstIndex { layout($0) != nil }
        #expect(row != nil)
        #expect(build.headingSegments == [0, row, row])
    }

    @Test func anOrgNoteNeverLaysOut() {
        let markdown = DocumentRenderPipeline.orgToMarkdown("* Notes\n::: {layout-ncol=2}\nA\n:::\n")
        let built = segments(markdown)
        #expect(built.allSatisfy { layout($0) == nil })
        #expect(text(built).joined().contains("::: {layout-ncol=2}"), "the line shows as written")
    }

    // MARK: Streaming

    @Test func anOpenLayoutDivStaysInTheStreamingTailUntilItCloses() {
        var parser = CommonMarkStreamingParser()
        let intro: [MarkdownBlock] = [.paragraph([.text("Intro.")])]
        var text = "Intro.\n\n::: {layout-ncol=2}\nA\n\nB"
        #expect(parser.parse(text).prefixBlocks == intro, "nothing of the open div freezes")
        text += "\n\nC"
        #expect(parser.parse(text).prefixBlocks == intro, "nor as it grows")
        text += "\n:::\n\nAfter."
        _ = parser.parse(text)
        text += " More."
        let after = parser.parse(text)
        #expect(after.tailBlocks == [.paragraph([.text("After. More.")])])
        #expect(after.prefixBlocks.count == 1 + 1 + 3 + 1, "the closed div froze whole: \(after.prefixBlocks)")
    }

    @Test func anUnclosedLayoutDivPastItsCapStopsHoldingItsBlocksOpen() {
        // Keeping an unclosed div's blocks open re-parses every one of them on every
        // tick, so a reply that never closes its div would cost the square of its
        // length. Past the cap the div keeps the cells it drew and later blocks flow
        // below it; every block is still in the document, in order.
        let limit = CommonMarkStreamingParser.openDivBlockLimit
        var parser = CommonMarkStreamingParser()
        let intro: [MarkdownBlock] = [.paragraph([.text("Intro.")])]
        var text = "Intro.\n\n::: {layout-ncol=2}"
        for index in 1 ... limit - 1 {
            text += "\n\nBlock \(index)."
            let parsed = parser.parse(text)
            #expect(parsed.prefixBlocks == intro, "the open div still holds its blocks at \(index): \(parsed.prefixBlocks)")
            #expect(parsed.tailBlocks.count == 1 + index, "the whole div is one open tail: \(parsed.tailBlocks)")
        }

        // The tick that trips the cap reports the tail it parsed; the freeze it started
        // holds from the next tick, which then keeps one block ahead of the last.
        for index in limit ... limit + 4 {
            text += "\n\nBlock \(index)."
            let parsed = parser.parse(text)
            #expect(parsed.blocks == parseCommonMark(text), "no block is lost past the cap: \(parsed.blocks)")
            if index > limit {
                #expect(parsed.tailBlocks.count <= 2, "the div no longer re-parses whole: \(parsed.tailBlocks)")
                #expect(parsed.prefixBlocks.count >= parsed.blocks.count - 2, "the div's blocks are frozen")
            }
        }
    }
}

/// The columns a layout row lays its cells in.
@MainActor
@Suite("Markdown layout row", .serialized)
struct MarkdownLayoutRowTests {
    @Test func cellsSitInColumnsOnlyWhileEachIsAtLeast280PointsWide() {
        // Two columns and their 12 pt gap at 572 pt are 280 pt each: an iPad, not an iPhone.
        #expect(MarkdownLayoutRowView.arrangedColumns(2, width: 572) == 2)
        #expect(MarkdownLayoutRowView.arrangedColumns(2, width: 571) == 1)
        #expect(MarkdownLayoutRowView.arrangedColumns(2, width: 370) == 1)
        #expect(MarkdownLayoutRowView.arrangedColumns(3, width: 864) == 3)
        #expect(MarkdownLayoutRowView.arrangedColumns(3, width: 700) == 1, "too narrow for three stacks them all")
        #expect(MarkdownLayoutRowView.columnWidth(2, width: 700) == 344)
        #expect(MarkdownLayoutRowView.columnWidth(2, width: 370) == 370)
    }

    @Test func aMessagesRowStandsSideBySideWhenWideAndStacksWhenNarrow() async throws {
        func cellFrames(width: CGFloat) throws -> [CGRect] {
            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: width, height: 800))
            defer { hideTestWindow(window) }
            let view = AssistantMarkdownContentView()
            view.translatesAutoresizingMaskIntoConstraints = false
            window.addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: window.topAnchor),
                view.leadingAnchor.constraint(equalTo: window.leadingAnchor),
                view.widthAnchor.constraint(equalToConstant: width),
            ])
            view.hostLayoutWidth = width
            view.apply(configuration: .make(
                content: "::: {layout-ncol=2}\nLeft cell.\n\nRight cell.\n:::", isStreaming: false, themeID: .dark
            ))
            window.layoutIfNeeded()
            let row = try #require(Self.first(MarkdownLayoutRowView.self, in: view))
            return Self.all(UIStackView.self, in: row)
                .filter { $0.accessibilityIdentifier?.hasPrefix("markdown.layout.") == true
                    && $0.accessibilityIdentifier?.contains(".cell.") == true }
                .map { $0.convert($0.bounds, to: row) }
        }
        let wide = try cellFrames(width: 700)
        #expect(wide.count == 2)
        #expect(abs(wide[0].minY - wide[1].minY) < 0.5 && wide[1].minX > wide[0].maxX, "side by side: \(wide)")
        #expect(abs(wide[0].width - 344) < 0.5, "two equal columns: \(wide)")
        let narrow = try cellFrames(width: 390)
        #expect(narrow.count == 2)
        #expect(abs(narrow[0].minX - narrow[1].minX) < 0.5 && narrow[1].minY >= narrow[0].maxY, "stacked: \(narrow)")
        #expect(abs(narrow[0].width - 390) < 0.5, "a stacked cell is the message's width: \(narrow)")
    }

    /// The reader measures what lies below the screen ahead of the scroll, then puts it aside
    /// until its row shows: a row put aside so must still hold its cells when scrolled to.
    @Test(.timeLimit(.minutes(1)))
    func aRowTheReaderMeasuredBelowTheScreenShowsItsCellsWhenScrolledTo() async throws {
        let filler = (1...20).map { "Paragraph \($0), long enough to wrap onto a second line in a phone-width reader column." }
        let note = "# Notes\n\n" + filler.joined(separator: "\n\n") + "\n\n::: {layout-ncol=2}\nLeft cell.\n\nRight cell.\n:::\n"
        let body = NativeFullScreenMarkdownBody(
            content: note, palette: ThemeID.dark.palette, reviewCommentSelectionRouter: nil, reviewCommentSourceContext: nil
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }
        await body.debugWaitForDocumentPreparationForTesting()
        let measured = await waitForMainActorCondition(timeout: .seconds(10)) {
            body.layoutIfNeeded()
            guard let item = body.debugRenderedSegmentIDsForTesting.firstIndex(where: { $0.kind == .layout }) else { return false }
            return body.debugHasFinalGeometryForTesting(item) && !body.debugHasDeferredReaderWorkForTesting
        }
        try #require(measured, "the reader measured the row ahead of the scroll")
        let item = try #require(body.debugRenderedSegmentIDsForTesting.firstIndex { $0.kind == .layout })
        let path = IndexPath(item: item, section: 0)
        let collectionView = body.collectionView
        try #require(collectionView.cellForItem(at: path) == nil, "the row starts below the screen")

        let frame = try #require(collectionView.layoutAttributesForItem(at: path)?.frame)
        collectionView.contentOffset.y = min(frame.minY - 40, collectionView.contentSize.height - collectionView.bounds.height)
        collectionView.layoutIfNeeded()
        let cell = try #require(collectionView.cellForItem(at: path))
        let row = try #require(Self.first(MarkdownLayoutRowView.self, in: cell))
        let shown = Self.all(UITextView.self, in: row).map { $0.text ?? "" }
        #expect(shown.contains { $0.contains("Left cell.") } && shown.contains { $0.contains("Right cell.") }, "the row shows \(shown)")
    }

    private static func all<View: UIView>(_ type: View.Type, in view: UIView) -> [View] {
        ((view as? View).map { [$0] } ?? []) + view.subviews.flatMap { all(type, in: $0) }
    }

    private static func first<View: UIView>(_ type: View.Type, in view: UIView) -> View? {
        all(type, in: view).first
    }
}
