import UIKit

/// Segment types for the flat renderer.
///
/// Built once from `[MarkdownBlock]` via `build(from:)`, then cached in `@State`.
/// All AttributedString construction happens at build time,
/// so consumers can render with a simple switch over pre-computed values.
enum FlatSegment: Sendable {
    case text(AttributedString)
    case codeBlock(language: String?, code: String)
    case table(headers: [[MarkdownInline]], rows: [[[MarkdownInline]]], alignments: [MarkdownTableAlignment?] = [])
    case thematicBreak
    /// A standalone image paragraph. The URL is fully resolved at build time
    /// using the workspace context or a host-file source. Rendered by `NativeMarkdownImageView`,
    /// no larger than `size` when the Markdown gives one.
    case image(alt: String, url: URL, size: MarkdownEmbedSize? = nil)
    /// An Oppi-authenticated native video embed from `![[video-file]]` or `![](video-file)`.
    case video(MarkdownVideoEmbed)
    /// An Oppi-authenticated native audio embed from `![[audio-file]]` or `![](audio-file)`.
    case audio(MarkdownAudioEmbed)
    /// An Oppi-authenticated native USDZ embed from `![[usdz-file]]` or `![](usdz-file)`.
    case usdz(MarkdownUSDZEmbed)
    /// A live stream of the document's server, `![label](stream:name)`: a compact live view
    /// (`NativeMarkdownLiveStreamView`), a still card in an export.
    case liveStream(MarkdownStreamEmbed)
    /// An HTML page running in place, from `![[page.html]]` or `![](page.html)`
    /// (`NativeMarkdownPageView`); its name on a card in an export.
    case page(MarkdownPageEmbed)
    /// A mermaid diagram code block. The applier decides whether to render
    /// the diagram or show as a code block based on streaming state.
    case mermaidDiagram(code: String)
    /// A map: a ` ```geojson ` or ` ```topojson ` fence (closed, it draws the
    /// map; open, it stays code), or such a file embedded with
    /// `![[route.geojson]]`. Its points and vertices link with the document's
    /// other blocks (`VegaLiteLinking`).
    case geoJSONMap(MarkdownDataBlock)
    /// A table grid: a ` ```csv ` or ` ```tsv ` fence sharing a column with a
    /// chart of the document (`VegaLiteLinking.headerShares`; a plain data
    /// fence stays code), or such a file embedded with `![[laps.csv]]`. It
    /// links with the document's other blocks by column name.
    case dataTable(MarkdownDataBlock)
    /// A top-level `::: {layout-ncol=N}` div: its blocks as cells in N equal
    /// columns (`MarkdownLayoutRowView`).
    case layout(Layout)
    /// A chart fence: Vega-Lite, or a Mermaid chart kind (pie, xychart,
    /// quadrantChart) that draws through its Vega-Lite translation. Closed
    /// fences draw the chart; its `data.url`s resolve against
    /// `sourceDirectory` (the document's folder), else the workspace root.
    case vegaLiteChart(code: String, sourceDirectory: String?, syntax: VegaLiteChartSyntax = .vegaLite)
    /// A LaTeX math code block. Rendered as a formula when the fence is
    /// closed, or as a syntax-highlighted code block while streaming.
    case latexBlock(code: String)

    /// A layout div's cells, in order: row by row, `columns` to a row.
    struct Layout: Sendable {
        let columns: Int
        let cells: [Cell]

        /// One cell: the segments of its blocks, each with its source lines.
        struct Cell: Sendable {
            let segments: [FlatSegment]
            let sourceLineRanges: [ClosedRange<Int>?]
        }
    }

    /// Convert CommonMark blocks into renderable segments.
    ///
    /// Adjacent text-like blocks are merged into a single `.text` segment so
    /// native selection can cross paragraph/list/heading boundaries.
    /// Code blocks and tables remain standalone segments.
    ///
    /// When image links resolve to remote, workspace-relative, or session file
    /// URLs, paragraph image inlines are promoted to `.image` segments instead
    /// of the alt-text fallback. Direct remote URL fetching is still gated by
    /// `NativeMarkdownImageView`.
    /// Cached paragraph separator. Created once to avoid repeated allocation.
    private static let paragraphSeparator = AttributedString("\n\n")

    static func build(
        from blocks: [MarkdownBlock],
        themeID: ThemeID = ThemeRuntimeState.currentThemeID(),
        serverID: String? = nil,
        workspaceID: String? = nil,
        sessionID: String? = nil,
        serverBaseURL: URL? = nil,
        /// Directory path of the source markdown file (e.g. "docs/").
        /// Used to resolve relative image paths like `images/foo.png`
        /// → `docs/images/foo.png` in the workspace.
        sourceDirectory: String? = nil,
        /// Source-session firstCheckout worktree for workspace image URLs.
        /// Nil/main omit the query so unrelated callers stay checkout-blind.
        worktreeId: String? = nil,
        /// Timeline markdown merges adjacent text-like blocks so native text
        /// selection can cross paragraphs. Full-screen readers can disable
        /// merging and virtualize at paragraph/list granularity while using the
        /// same parser and render views.
        mergeAdjacentTextSegments: Bool = true
    ) -> [Self] {
        buildResult(
            from: blocks,
            themeID: themeID,
            serverID: serverID,
            workspaceID: workspaceID,
            sessionID: sessionID,
            serverBaseURL: serverBaseURL,
            sourceDirectory: sourceDirectory,
            worktreeId: worktreeId,
            mergeAdjacentTextSegments: mergeAdjacentTextSegments
        ).segments
    }

    static func buildWithSourceLineRanges(
        from blocks: [LocatedMarkdownBlock],
        themeID: ThemeID = ThemeRuntimeState.currentThemeID(),
        serverID: String? = nil,
        workspaceID: String? = nil,
        sessionID: String? = nil,
        serverBaseURL: URL? = nil,
        sourceDirectory: String? = nil,
        worktreeId: String? = nil,
        mergeAdjacentTextSegments: Bool = true,
        splitsAtHeadings: Bool = false
    ) -> BuildResult {
        buildResult(
            from: blocks.map(\.block),
            themeID: themeID,
            serverID: serverID,
            workspaceID: workspaceID,
            sessionID: sessionID,
            serverBaseURL: serverBaseURL,
            sourceDirectory: sourceDirectory,
            worktreeId: worktreeId,
            sourceLineRanges: blocks.map(\.lineRange),
            mergeAdjacentTextSegments: mergeAdjacentTextSegments,
            splitsAtHeadings: splitsAtHeadings
        ).boundingTextSegments()
    }

    private static func buildResult(
        from blocks: [MarkdownBlock],
        themeID: ThemeID,
        serverID: String?,
        workspaceID: String?,
        sessionID: String?,
        serverBaseURL: URL?,
        sourceDirectory: String?,
        worktreeId: String? = nil,
        sourceLineRanges: [ClosedRange<Int>?]? = nil,
        mergeAdjacentTextSegments: Bool,
        splitsAtHeadings: Bool = false
    ) -> BuildResult {
        let rewritten = MarkdownWikiLinkRewriter.rewrite(
            blocks: blocks,
            serverID: serverID,
            workspaceID: workspaceID,
            sessionID: sessionID,
            sourceDirectory: sourceDirectory,
            linksHeadings: splitsAtHeadings
        )
        let (blocks, sourceLineRanges) = MarkdownTaskListSplit.split(rewritten, lineRanges: sourceLineRanges)
        let scope = BuildScope(
            palette: themeID.palette,
            serverID: serverID,
            workspaceID: workspaceID,
            sessionID: sessionID,
            serverBaseURL: serverBaseURL,
            sourceDirectory: sourceDirectory,
            worktreeId: worktreeId,
            chartFields: ChartFields(blocks)
        )
        return build(
            blocks,
            lineRanges: sourceLineRanges,
            scope: scope,
            mergeAdjacentTextSegments: mergeAdjacentTextSegments,
            splitsAtHeadings: splitsAtHeadings
        )
    }

    /// What every block of one document builds against.
    private struct BuildScope {
        let palette: ThemePalette
        let serverID: String?
        let workspaceID: String?
        let sessionID: String?
        let serverBaseURL: URL?
        let sourceDirectory: String?
        let worktreeId: String?
        let chartFields: ChartFields
    }

    /// The fields a document's charts encode, read the first time a plain
    /// csv fence asks: a fence sharing one draws as a linked table. The whole
    /// document's, so a fence in a layout cell links with a chart beside it.
    private final class ChartFields {
        private let blocks: [MarkdownBlock]
        private lazy var encoded: Set<String> = VegaLiteLinking.columns(specs: blocks.compactMap { block in
            guard case .codeBlock(let info?, let spec) = block, MarkdownFence.language(info) == "vega-lite" else { return nil }
            return spec
        }).encoded

        init(_ blocks: [MarkdownBlock]) {
            self.blocks = blocks
        }

        func linkTable(_ code: String, language: String) -> Bool {
            VegaLiteLinking.headerShares(code, language: language, with: encoded)
        }
    }

    /// The segments of `blocks`, rewritten and split already: the document's,
    /// and each layout cell's.
    private static func build(
        _ blocks: [MarkdownBlock],
        lineRanges sourceLineRanges: [ClosedRange<Int>?]?,
        scope: BuildScope,
        mergeAdjacentTextSegments: Bool,
        splitsAtHeadings: Bool
    ) -> BuildResult {
        let palette = scope.palette
        let serverID = scope.serverID
        let workspaceID = scope.workspaceID
        let sessionID = scope.sessionID
        let serverBaseURL = scope.serverBaseURL
        let sourceDirectory = scope.sourceDirectory
        let worktreeId = scope.worktreeId
        var result: [Self] = []
        result.reserveCapacity(blocks.count)
        var resultLineRanges: [ClosedRange<Int>?] = []
        resultLineRanges.reserveCapacity(blocks.count)

        var pendingText = AttributedString()
        var pendingTextLineRange: ClosedRange<Int>?
        var hasPendingText = false
        var headingSegments: [Int?] = []

        func mergedLineRange(_ lhs: ClosedRange<Int>?, _ rhs: ClosedRange<Int>?) -> ClosedRange<Int>? {
            switch (lhs, rhs) {
            case (nil, nil):
                return nil
            case (let range?, nil), (nil, let range?):
                return range
            case (let lhs?, let rhs?):
                return min(lhs.lowerBound, rhs.lowerBound)...max(lhs.upperBound, rhs.upperBound)
            }
        }

        func sourceLineRange(at index: Int) -> ClosedRange<Int>? {
            guard let sourceLineRanges, sourceLineRanges.indices.contains(index) else { return nil }
            return sourceLineRanges[index]
        }

        func appendSegment(_ segment: Self, lineRange: ClosedRange<Int>?) {
            result.append(segment)
            resultLineRanges.append(lineRange)
        }

        func flushPendingText() {
            guard hasPendingText, !pendingText.characters.isEmpty else { return }
            appendSegment(.text(pendingText), lineRange: pendingTextLineRange)
            pendingText = AttributedString()
            pendingTextLineRange = nil
            hasPendingText = false
        }

        func appendTextBlock(_ attributed: AttributedString, lineRange: ClosedRange<Int>?) {
            guard !attributed.characters.isEmpty else { return }
            guard mergeAdjacentTextSegments else {
                flushPendingText()
                appendSegment(.text(attributed), lineRange: lineRange)
                return
            }
            if hasPendingText {
                pendingText.append(paragraphSeparator)
            }
            pendingText.append(attributed)
            pendingTextLineRange = mergedLineRange(pendingTextLineRange, lineRange)
            hasPendingText = true
        }

        func appendCodeSegment(language: String?, code: String, lineRange: ClosedRange<Int>?) {
            if let lang = language {
                let fenceLanguage = MarkdownFence.language(lang)
                if let kind = MarkdownDataKind(fence: fenceLanguage) {
                    switch kind.presentation {
                    case .map:
                        appendSegment(.geoJSONMap(.fence(kind, code: code)), lineRange: lineRange)
                        return
                    case .table:
                        if scope.chartFields.linkTable(code, language: fenceLanguage) {
                            appendSegment(.dataTable(.fence(kind, code: code)), lineRange: lineRange)
                            return
                        }
                    }
                } else if fenceLanguage == "vega-lite" {
                    appendSegment(.vegaLiteChart(code: code, sourceDirectory: sourceDirectory), lineRange: lineRange)
                    return
                }
            }
            if let lang = language, SyntaxLanguage.detect(lang) == .mermaid {
                let segment: Self = MermaidParser.isChart(code)
                    ? .vegaLiteChart(code: code, sourceDirectory: sourceDirectory, syntax: .mermaid)
                    : .mermaidDiagram(code: code)
                appendSegment(segment, lineRange: lineRange)
            } else if let lang = language, SyntaxLanguage.detect(lang) == .latex {
                appendSegment(.latexBlock(code: code), lineRange: lineRange)
            } else {
                appendSegment(.codeBlock(language: language, code: code), lineRange: lineRange)
            }
        }

        // Render list item text as attributed lines, but keep nested block-level
        // nodes (fenced code, tables, thematic breaks) as standalone segments.
        // This preserves code fences inside list items instead of dropping them.
        func appendListBlock(
            items: [[MarkdownBlock]],
            lineRange: ClosedRange<Int>?,
            markerForItem: (Int) -> String,
            continuationForItem: (Int) -> String
        ) {
            var textLines: [AttributedString] = []
            textLines.reserveCapacity(items.count)

            func marker(_ itemIndex: Int) -> AttributedString {
                Self.listMarker(markerForItem(itemIndex), color: palette.ui.mdListBullet)
            }

            func continuation(_ itemIndex: Int) -> AttributedString {
                Self.listContinuation(continuationForItem(itemIndex))
            }

            func markerLine(_ itemIndex: Int) -> AttributedString {
                Self.listLine(prefix: marker(itemIndex), content: AttributedString())
            }

            func flushListTextLines() {
                guard !textLines.isEmpty else { return }
                var merged = AttributedString()
                for (lineIndex, line) in textLines.enumerated() {
                    if lineIndex > 0 {
                        merged.append(AttributedString("\n"))
                    }
                    merged.append(line)
                }
                appendTextBlock(merged, lineRange: lineRange)
                textLines.removeAll(keepingCapacity: true)
            }

            for (itemIndex, itemBlocks) in items.enumerated() {
                var itemHasPrefix = false
                var emittedAnyRenderable = false

                func appendItemText(_ content: AttributedString) {
                    guard !content.characters.isEmpty else { return }

                    let prefix = itemHasPrefix ? continuation(itemIndex) : marker(itemIndex)
                    let continuationPrefix = continuation(itemIndex)
                    textLines.append(contentsOf: Self.listLines(
                        prefix: prefix, continuation: continuationPrefix, content: content
                    ))
                    itemHasPrefix = true
                    emittedAnyRenderable = true
                }

                func appendNestedList(_ nested: AttributedString) {
                    guard !nested.characters.isEmpty else { return }
                    if !itemHasPrefix {
                        textLines.append(markerLine(itemIndex))
                        itemHasPrefix = true
                    }
                    textLines.append(nested)
                    emittedAnyRenderable = true
                }

                for itemBlock in itemBlocks {
                    switch itemBlock {
                    case .codeBlock(let language, let code):
                        if !itemHasPrefix {
                            textLines.append(markerLine(itemIndex))
                            itemHasPrefix = true
                        }
                        flushListTextLines()
                        flushPendingText()
                        appendCodeSegment(language: language, code: code, lineRange: lineRange)
                        emittedAnyRenderable = true

                    case .math(let math, let isClosed):
                        let segment = mathSegment(math, isClosed: isClosed, palette: palette)
                        if case .text(let attributed) = segment {
                            appendItemText(attributed)
                            continue
                        }
                        if !itemHasPrefix {
                            textLines.append(markerLine(itemIndex))
                            itemHasPrefix = true
                        }
                        flushListTextLines()
                        flushPendingText()
                        appendSegment(segment, lineRange: lineRange)
                        emittedAnyRenderable = true

                    case .table(let headers, let rows, let alignments):
                        if !itemHasPrefix {
                            textLines.append(markerLine(itemIndex))
                            itemHasPrefix = true
                        }
                        flushListTextLines()
                        flushPendingText()
                        appendSegment(.table(headers: headers, rows: rows, alignments: alignments), lineRange: lineRange)
                        emittedAnyRenderable = true

                    case .thematicBreak:
                        if !itemHasPrefix {
                            textLines.append(markerLine(itemIndex))
                            itemHasPrefix = true
                        }
                        flushListTextLines()
                        flushPendingText()
                        appendSegment(.thematicBreak, lineRange: lineRange)
                        emittedAnyRenderable = true

                    case .unorderedList(let nestedItems):
                        let nestedBlock = MarkdownBlock.unorderedList(nestedItems)
                        if Self.containsStandaloneListBlock(nestedBlock) {
                            flushListTextLines()
                            flushPendingText()
                            appendListBlock(
                                items: nestedItems,
                                lineRange: lineRange,
                                markerForItem: { _ in "    • " },
                                continuationForItem: { _ in "      " }
                            )
                        } else {
                            appendNestedList(Self.unorderedListAttributedString(
                                items: nestedItems,
                                palette: palette,
                                defaultTextColor: nil,
                                indent: continuationForItem(itemIndex)
                            ))
                        }

                    case .orderedList(let start, let nestedItems):
                        let nestedBlock = MarkdownBlock.orderedList(start: start, nestedItems)
                        if Self.containsStandaloneListBlock(nestedBlock) {
                            flushListTextLines()
                            flushPendingText()
                            appendListBlock(
                                items: nestedItems,
                                lineRange: lineRange,
                                markerForItem: { nestedIndex in "    \(start + nestedIndex). " },
                                continuationForItem: { nestedIndex in
                                    String(repeating: " ", count: "    \(start + nestedIndex). ".count)
                                }
                            )
                        } else {
                            appendNestedList(Self.orderedListAttributedString(
                                items: nestedItems,
                                start: start,
                                palette: palette,
                                defaultTextColor: nil,
                                indent: continuationForItem(itemIndex)
                            ))
                        }

                    case .paragraph(let inlines):
                        if Self.inlinesContainPromotedMediaEmbed(inlines),
                           let imageSegments = resolveParagraphImageSegments(
                            inlines: inlines,
                            palette: palette,
                            serverID: serverID,
                            workspaceID: workspaceID,
                            sessionID: sessionID,
                            serverBaseURL: serverBaseURL,
                            sourceDirectory: sourceDirectory,
                            worktreeId: worktreeId
                           ) {
                            for segment in imageSegments {
                                if case .text(let attributed) = segment {
                                    appendItemText(attributed)
                                    continue
                                }
                                if !itemHasPrefix {
                                    textLines.append(markerLine(itemIndex))
                                    itemHasPrefix = true
                                }
                                flushListTextLines()
                                flushPendingText()
                                appendSegment(segment, lineRange: lineRange)
                                emittedAnyRenderable = true
                            }
                        } else {
                            appendItemText(Self.attributedString(for: itemBlock, palette: palette))
                        }

                    default:
                        appendItemText(Self.attributedString(for: itemBlock, palette: palette))
                    }
                }

                if !emittedAnyRenderable, !itemHasPrefix {
                    textLines.append(markerLine(itemIndex))
                }
            }

            flushListTextLines()
        }

        // Divs open at the top level whose blocks flow on as plain blocks; a
        // layout div inside one is plain too. A `.stats` or `.live` div holds
        // where its segments start (`FlatSegment.applying`).
        var openDivs: [DivClasses?] = []
        var blockIndex = 0
        while blockIndex < blocks.count {
            let block = blocks[blockIndex]
            let lineRange = sourceLineRange(at: blockIndex)
            blockIndex += 1

            switch block {
            case .codeBlock(let language, let code):
                flushPendingText()
                appendCodeSegment(language: language, code: code, lineRange: lineRange)

            case .divFence(let fence):
                // Fence lines never draw. A top-level `layout-ncol` div becomes
                // one row of cells; any other div's blocks flow on as if its
                // fences were not there.
                guard fence.isOpening else {
                    if case let div?? = openDivs.popLast() { result = Self.applying(div, to: result) }
                    continue
                }
                guard openDivs.isEmpty, let columns = fence.layoutColumns else {
                    if fence.isStats || fence.isLive { flushPendingText() }
                    openDivs.append(DivClasses(fence, start: result.count))
                    continue
                }
                let opener = blockIndex - 1
                let close = Self.closingFence(of: opener, in: blocks)
                blockIndex = min(close + 1, blocks.count)
                let cells = Self.layoutCells(blocks, from: opener + 1, to: close).map { cell in
                    build(
                        cell.map { blocks[$0] },
                        lineRanges: sourceLineRanges.map { _ in cell.map { sourceLineRange(at: $0) } },
                        scope: scope,
                        mergeAdjacentTextSegments: true,
                        splitsAtHeadings: false
                    )
                }.filter { !$0.segments.isEmpty }
                flushPendingText()
                // A heading in a cell scrolls to its row.
                let headings = blocks[(opener + 1) ..< close].count { if case .heading = $0 { true } else { false } }
                let opensSegment = splitsAtHeadings || !mergeAdjacentTextSegments
                headingSegments += Array(repeating: opensSegment && !cells.isEmpty ? result.count : nil, count: headings)
                guard !cells.isEmpty else { continue }
                appendSegment(
                    .layout(Layout(
                        columns: columns,
                        cells: cells.map { Layout.Cell(segments: $0.segments, sourceLineRanges: $0.sourceLineRanges) }
                    )),
                    lineRange: mergedLineRange(lineRange, sourceLineRange(at: min(close, blocks.count - 1)))
                )

            case .table(let headers, let rows, let alignments):
                flushPendingText()
                appendSegment(.table(headers: headers, rows: rows, alignments: alignments), lineRange: lineRange)

            case .thematicBreak:
                flushPendingText()
                appendSegment(.thematicBreak, lineRange: lineRange)

            case .math(let math, let isClosed):
                let segment = mathSegment(math, isClosed: isClosed, palette: palette)
                if case .text(let attributed) = segment {
                    appendTextBlock(attributed, lineRange: lineRange)
                } else {
                    flushPendingText()
                    appendSegment(segment, lineRange: lineRange)
                }

            case .paragraph(let inlines):
                // Images, media embeds and display formulas become segments of
                // their own; the text around them stays text.
                if let imageSegments = resolveParagraphImageSegments(
                    inlines: inlines,
                    palette: palette,
                    serverID: serverID,
                    workspaceID: workspaceID,
                    sessionID: sessionID,
                    serverBaseURL: serverBaseURL,
                    sourceDirectory: sourceDirectory,
                    worktreeId: worktreeId
                ) {
                    for segment in imageSegments {
                        if case .text(let attributed) = segment {
                            appendTextBlock(attributed, lineRange: lineRange)
                        } else {
                            flushPendingText()
                            appendSegment(segment, lineRange: lineRange)
                        }
                    }
                } else {
                    let attributed = Self.attributedString(for: block, palette: palette)
                    appendTextBlock(attributed, lineRange: lineRange)
                }

            case .unorderedList(let items):
                appendListBlock(
                    items: items,
                    lineRange: lineRange,
                    markerForItem: { _ in "  • " },
                    continuationForItem: { _ in "    " }
                )

            case .orderedList(let start, let items):
                appendListBlock(
                    items: items,
                    lineRange: lineRange,
                    markerForItem: { itemIndex in "  \(start + itemIndex). " },
                    continuationForItem: { itemIndex in
                        String(repeating: " ", count: "  \(start + itemIndex). ".count)
                    }
                )

            case .blockQuote(let children):
                if children.contains(where: Self.containsStandaloneListBlock) {
                    for child in children {
                        if case .math(let math, let isClosed) = child {
                            let segment = mathSegment(math, isClosed: isClosed, palette: palette)
                            if case .text(let attributed) = segment {
                                appendTextBlock(Self.applyingQuoteChrome(to: attributed, palette: palette), lineRange: lineRange)
                            } else {
                                flushPendingText()
                                appendSegment(segment, lineRange: lineRange)
                            }
                        } else if case .paragraph(let inlines) = child,
                           Self.inlinesContainPromotedMediaEmbed(inlines),
                           let imageSegments = resolveParagraphImageSegments(
                            inlines: inlines,
                            palette: palette,
                            serverID: serverID,
                            workspaceID: workspaceID,
                            sessionID: sessionID,
                            serverBaseURL: serverBaseURL,
                            sourceDirectory: sourceDirectory,
                            worktreeId: worktreeId
                           ) {
                            for segment in imageSegments {
                                if case .text(let attributed) = segment {
                                    appendTextBlock(
                                        Self.applyingQuoteChrome(to: attributed, palette: palette),
                                        lineRange: lineRange
                                    )
                                } else {
                                    flushPendingText()
                                    appendSegment(segment, lineRange: lineRange)
                                }
                            }
                        } else {
                            appendTextBlock(
                                Self.attributedString(for: .blockQuote([child]), palette: palette),
                                lineRange: lineRange
                            )
                        }
                    }
                } else {
                    appendTextBlock(
                        Self.attributedString(for: block, palette: palette),
                        lineRange: lineRange
                    )
                }

            case .heading:
                // A heading that opens its own segment can be scrolled to.
                let attributed = Self.attributedString(for: block, palette: palette)
                let opensSegment = splitsAtHeadings || !mergeAdjacentTextSegments
                if opensSegment { flushPendingText() }
                headingSegments.append(opensSegment && !attributed.characters.isEmpty ? result.count : nil)
                appendTextBlock(attributed, lineRange: lineRange)

            default:
                let attributed = Self.attributedString(for: block, palette: palette)
                appendTextBlock(attributed, lineRange: lineRange)
            }
        }

        flushPendingText()
        return BuildResult(
            segments: result,
            sourceLineRanges: resultLineRanges,
            headingSegments: headingSegments
        )
    }

    /// The index of the fence that closes the div `opener` opens, or
    /// `blocks.count` when none does: an unclosed div runs to the end, as an
    /// unclosed code fence does.
    private static func closingFence(of opener: Int, in blocks: [MarkdownBlock]) -> Int {
        var depth = 0
        for index in opener ..< blocks.count {
            guard case .divFence(let fence) = blocks[index] else { continue }
            depth += fence.isOpening ? 1 : -1
            if depth == 0 { return index }
        }
        return blocks.count
    }

    /// A layout div's cells, as indexes into `blocks`, Quarto's way: each block
    /// is a cell, a heading joins the block after it, and a div inside is one
    /// cell of its blocks, its own fences hidden.
    private static func layoutCells(_ blocks: [MarkdownBlock], from start: Int, to end: Int) -> [[Int]] {
        var cells: [[Int]] = []
        var headings: [Int] = []
        var index = start
        while index < end {
            switch blocks[index] {
            case .divFence(let fence) where fence.isOpening:
                let close = min(closingFence(of: index, in: blocks), end)
                cells.append(headings + (index + 1 ..< close).filter {
                    if case .divFence = blocks[$0] { false } else { true }
                })
                headings = []
                index = close + 1
            case .divFence:
                index += 1
            case .heading:
                headings.append(index)
                index += 1
            default:
                cells.append(headings + [index])
                headings = []
                index += 1
            }
        }
        if !headings.isEmpty { cells.append(headings) }
        return cells
    }

    private static func containsStandaloneListBlock(_ block: MarkdownBlock) -> Bool {
        switch block {
        case .codeBlock, .table, .thematicBreak, .math:
            true
        case .paragraph(let inlines):
            inlinesContainPromotedMediaEmbed(inlines)
        case .unorderedList(let items), .orderedList(_, let items):
            items.flatMap { $0 }.contains(where: containsStandaloneListBlock)
        case .blockQuote(let children):
            children.contains(where: containsStandaloneListBlock)
        case .taskList(let items):
            items.flatMap(\.content).contains(where: containsStandaloneListBlock)
        case .heading, .htmlBlock, .divFence:
            false
        }
    }

    /// Whether a paragraph inside a list or quote holds something drawn as its
    /// own view: a media embed or display formula anywhere, or an image at the
    /// paragraph's top level (`resolveParagraphImageSegments` promotes only
    /// those; an image inside a link stays its alt text).
    private static func inlinesContainPromotedMediaEmbed(_ inlines: [MarkdownInline]) -> Bool {
        inlines.contains { if case .image = $0 { true } else { false } } || inlinesContainMediaEmbed(inlines)
    }

    private static func inlinesContainMediaEmbed(_ inlines: [MarkdownInline]) -> Bool {
        inlines.contains { inline in
            switch inline {
            case .videoEmbed, .audioEmbed, .usdzEmbed, .dataEmbed, .streamEmbed, .pageEmbed:
                return true
            case .math(let math):
                return math.isDisplay
            case .emphasis(let children),
                 .strong(let children),
                 .strikethrough(let children),
                 .styled(_, let children),
                 .link(let children, _):
                return inlinesContainMediaEmbed(children)
            case .text, .code, .image, .softBreak, .hardBreak, .html:
                return false
            }
        }
    }

    private static func listMarker(_ text: String, color: UIColor) -> AttributedString {
        var marker = AttributedString(text)
        marker.uiKit.foregroundColor = color
        marker.uiKit.font = AppFont.messageBody
        return marker
    }

    private static func listContinuation(_ text: String) -> AttributedString {
        var continuation = AttributedString(text)
        continuation.uiKit.font = AppFont.messageBody
        return continuation
    }

    /// One list line: its marker or continuation indent, with the hanging indent
    /// that starts a wrapped line under the item's text. Measured from the prefix's
    /// own glyphs so the bullet's font and the indent agree with what is drawn.
    private static func listLine(prefix: AttributedString, content: AttributedString) -> AttributedString {
        var line = prefix
        line.append(content)
        let style = NSMutableParagraphStyle()
        style.firstLineHeadIndent = 0
        style.headIndent = NSAttributedString(prefix).size().width
        line.setParagraphStyle(style)
        return line
    }

    /// Splits `content` on its line breaks and stamps each line with `prefix` (the
    /// first) or `continuation`, so every line in a list item hangs under its text.
    private static func listLines(
        prefix: AttributedString,
        continuation: AttributedString,
        content: AttributedString
    ) -> [AttributedString] {
        var lines: [AttributedString] = []
        var start = content.startIndex
        var cursor = content.startIndex
        var first = true
        while cursor < content.endIndex {
            let character = content.characters[cursor]
            let next = content.characters.index(after: cursor)
            if character == "\n" {
                let linePrefix = first ? prefix : continuation
                lines.append(listLine(prefix: linePrefix, content: AttributedString(content[start..<cursor])))
                first = false
                start = next
            }
            cursor = next
        }
        let linePrefix = first ? prefix : continuation
        let last = AttributedString(content[start..<content.endIndex])
        if !last.characters.isEmpty || lines.isEmpty {
            lines.append(listLine(prefix: linePrefix, content: last))
        }
        return lines
    }

    private static func joinedListLines(_ lines: [AttributedString]) -> AttributedString {
        var result = AttributedString()
        for (index, line) in lines.enumerated() {
            if index > 0 { result.append(AttributedString("\n")) }
            result.append(line)
        }
        return result
    }

    private static func unorderedListAttributedString(
        items: [[MarkdownBlock]],
        palette: ThemePalette,
        defaultTextColor: UIColor?,
        indent: String
    ) -> AttributedString {
        listAttributedString(
            items: items,
            palette: palette,
            defaultTextColor: defaultTextColor,
            markerText: { _ in indent + "  • " },
            continuationText: { _ in indent + "    " },
            nestedList: { block, nestedIndent in
                switch block {
                case .unorderedList(let nestedItems):
                    return unorderedListAttributedString(
                        items: nestedItems, palette: palette, defaultTextColor: defaultTextColor, indent: nestedIndent
                    )
                case .orderedList(let start, let nestedItems):
                    return orderedListAttributedString(
                        items: nestedItems, start: start, palette: palette,
                        defaultTextColor: defaultTextColor, indent: nestedIndent
                    )
                default:
                    return AttributedString()
                }
            }
        )
    }

    private static func orderedListAttributedString(
        items: [[MarkdownBlock]],
        start: Int,
        palette: ThemePalette,
        defaultTextColor: UIColor?,
        indent: String
    ) -> AttributedString {
        listAttributedString(
            items: items,
            palette: palette,
            defaultTextColor: defaultTextColor,
            markerText: { index in indent + "  \(start + index). " },
            continuationText: { _ in indent + "     " },
            nestedList: { block, nestedIndent in
                switch block {
                case .unorderedList(let nestedItems):
                    return unorderedListAttributedString(
                        items: nestedItems, palette: palette, defaultTextColor: defaultTextColor, indent: nestedIndent
                    )
                case .orderedList(let nestedStart, let nestedItems):
                    return orderedListAttributedString(
                        items: nestedItems, start: nestedStart, palette: palette,
                        defaultTextColor: defaultTextColor, indent: nestedIndent
                    )
                default:
                    return AttributedString()
                }
            }
        )
    }

    private static func listAttributedString(
        items: [[MarkdownBlock]],
        palette: ThemePalette,
        defaultTextColor: UIColor?,
        markerText: (Int) -> String,
        continuationText: (Int) -> String,
        nestedList: (MarkdownBlock, String) -> AttributedString
    ) -> AttributedString {
        var lines: [AttributedString] = []
        for (index, blocks) in items.enumerated() {
            let marker = listMarker(markerText(index), color: palette.ui.mdListBullet)
            let continuation = listContinuation(continuationText(index))
            var hasContent = false

            for block in blocks {
                switch block {
                case .unorderedList, .orderedList:
                    let nested = nestedList(block, continuationText(index))
                    guard !nested.characters.isEmpty else { continue }
                    if !hasContent {
                        lines.append(listLine(prefix: marker, content: AttributedString()))
                        hasContent = true
                    }
                    lines.append(nested)
                default:
                    let content = attributedString(for: block, palette: palette, defaultTextColor: defaultTextColor)
                    guard !content.characters.isEmpty else { continue }
                    let prefix = hasContent ? continuation : marker
                    lines.append(contentsOf: listLines(prefix: prefix, continuation: continuation, content: content))
                    hasContent = true
                }
            }

            if !hasContent {
                lines.append(listLine(prefix: marker, content: AttributedString()))
            }
        }
        return joinedListLines(lines)
    }

    private static func applyingQuoteChrome(
        to attributed: AttributedString,
        palette: ThemePalette
    ) -> AttributedString {
        if attributed.characters.contains("▎") {
            return attributed
        }
        var quoted = AttributedString("▎ ")
        quoted.uiKit.foregroundColor = palette.ui.mdQuoteBorder
        var body = attributed
        body.uiKit.foregroundColor = palette.ui.mdQuote
        quoted.append(body)
        return quoted
    }

    // MARK: - Formulas

    /// A display formula's segment, or its source as text when the block is
    /// still open (streaming, or a closer that never came) or the TeX parser
    /// rejects it: what was written stays readable.
    private static func mathSegment(_ math: MarkdownMath, isClosed: Bool, palette: ThemePalette) -> Self {
        if isClosed, TeXMathParser().parseValidated(math.latex).isRenderable { return .latexBlock(code: math.latex) }
        var container = AttributeContainer()
        container.uiKit.foregroundColor = palette.ui.fg
        container.uiKit.font = AppFont.messageBody
        return .text(AttributedString(math.source, attributes: container))
    }

    // MARK: - Image URL Resolution

    /// Split paragraph inlines around resolvable markdown images.
    ///
    /// Image-only paragraphs become a single `.image` segment. Mixed paragraphs
    /// become text/image/text segments so syntax like
    /// `Before ![diagram](diagram.jpeg) after` renders the JPEG instead of the
    /// bracketed alt-text fallback.
    private static func resolveParagraphImageSegments(
        inlines: [MarkdownInline],
        palette: ThemePalette,
        serverID: String?,
        workspaceID: String?,
        sessionID: String?,
        serverBaseURL: URL?,
        sourceDirectory: String? = nil,
        worktreeId: String? = nil
    ) -> [Self]? {
        #if DEBUG
        warnIfRelativeImagesNeedWorkspaceContext(inlines: inlines, workspaceID: workspaceID)
        #endif

        var segments: [Self] = []
        var pendingInlines: [MarkdownInline] = []
        var promotedAnyImage = false

        func flushPendingInlines() {
            guard inlineChunkHasVisibleFallback(pendingInlines) else {
                pendingInlines.removeAll(keepingCapacity: true)
                return
            }

            // The line break beside a promoted image or embed ends at that
            // view; kept, it would draw an empty line (with quote chrome in a quote).
            func isBreak(_ inline: MarkdownInline) -> Bool {
                if case .softBreak = inline { true } else if case .hardBreak = inline { true } else { false }
            }
            let trimmed = Array(pendingInlines.drop(while: isBreak).reversed().drop(while: isBreak).reversed())
            let attributed = attributedString(for: .paragraph(trimmed), palette: palette)
            if !attributed.characters.isEmpty {
                segments.append(.text(attributed))
            }
            pendingInlines.removeAll(keepingCapacity: true)
        }

        for inline in inlines {
            if case .math(let math) = inline, math.isDisplay {
                flushPendingInlines()
                segments.append(mathSegment(math, isClosed: true, palette: palette))
                promotedAnyImage = true
            } else if case .videoEmbed(let embed) = inline {
                flushPendingInlines()
                segments.append(.video(embed))
                promotedAnyImage = true
            } else if case .audioEmbed(let embed) = inline {
                flushPendingInlines()
                segments.append(.audio(embed))
                promotedAnyImage = true
            } else if case .usdzEmbed(let embed) = inline {
                flushPendingInlines()
                segments.append(.usdz(embed))
                promotedAnyImage = true
            } else if case .dataEmbed(let embed) = inline {
                flushPendingInlines()
                switch embed.kind.presentation {
                case .table: segments.append(.dataTable(.file(embed)))
                case .map: segments.append(.geoJSONMap(.file(embed)))
                }
                promotedAnyImage = true
            } else if case .streamEmbed(let embed) = inline {
                flushPendingInlines()
                segments.append(.liveStream(embed))
                promotedAnyImage = true
            } else if case .pageEmbed(let embed) = inline {
                flushPendingInlines()
                segments.append(.page(embed))
                promotedAnyImage = true
            } else if case .image(let alt, let source, let size) = inline,
               let imageURL = resolveImageURL(
                   source: source,
                   serverID: serverID,
                   workspaceID: workspaceID,
                   sessionID: sessionID,
                   serverBaseURL: serverBaseURL,
                   sourceDirectory: sourceDirectory,
                   worktreeId: worktreeId
               ) {
                flushPendingInlines()
                segments.append(.image(alt: alt, url: imageURL, size: size))
                promotedAnyImage = true
            } else {
                pendingInlines.append(inline)
            }
        }

        flushPendingInlines()
        return promotedAnyImage ? segments : nil
    }

    #if DEBUG
    private static func warnIfRelativeImagesNeedWorkspaceContext(
        inlines: [MarkdownInline],
        workspaceID: String?
    ) {
        guard workspaceID == nil else { return }
        for inline in inlines {
            if case .image(_, let source, _) = inline,
               let source, !source.isEmpty,
               !source.hasPrefix("data:"),
               !source.hasPrefix("http://"),
               !source.hasPrefix("https://"),
               !source.hasPrefix("/"),
               !source.hasPrefix("~") {
                print("[FlatSegment] WARNING: relative image but workspaceID is nil — workspace context not threaded to this rendering path")
                return
            }
        }
    }
    #endif

    private static func inlineChunkHasVisibleFallback(_ inlines: [MarkdownInline]) -> Bool {
        for inline in inlines {
            switch inline {
            case .text(let string), .html(let string), .code(let string):
                if !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return true
                }
            case .image, .videoEmbed, .audioEmbed, .usdzEmbed, .dataEmbed, .streamEmbed, .pageEmbed, .math:
                return true
            case .emphasis(let children),
                 .strong(let children),
                 .strikethrough(let children),
                 .styled(_, let children),
                 .link(let children, _):
                if inlineChunkHasVisibleFallback(children) {
                    return true
                }
            case .softBreak, .hardBreak:
                continue
            }
        }
        return false
    }

    /// Resolve a markdown image source to a loadable URL.
    ///
    /// The wiki rewriter classifies origin first and already joins markdown
    /// image destinations against `sourceDirectory`. This resolver only maps
    /// an allowed source onto a fetch URL:
    /// - **Workspace-relative paths**: workspace file API when `workspaceID`
    ///   and `serverBaseURL` are set. `worktreeId` is the source-session
    ///   firstCheckout; nil/main omit the query so cache identity stays
    ///   checkout-aware.
    /// - **Owner-host paths** (`/`, `~/`, local `file://`): `HostFileURL`,
    ///   fetched later with an authenticated host-origin current-file GET.
    /// - **Absolute http(s) URLs**: passed through for tap-to-load / block.
    ///
    /// Skips `data:` URIs and other non-file schemes.
    static func resolveImageURL(
        source: String?,
        serverID: String?,
        workspaceID: String?,
        sessionID: String?,
        serverBaseURL: URL?,
        sourceDirectory: String? = nil,
        worktreeId: String? = nil
    ) -> URL? {
        guard let source, !source.isEmpty else { return nil }
        _ = sourceDirectory

        // Skip data: URIs — they can be huge and aren't practical inline.
        if source.hasPrefix("data:") {
            return nil
        }

        // Absolute URL (http/https) — pass through directly.
        if let url = URL(string: source), let scheme = url.scheme,
           scheme == "http" || scheme == "https" {
            return url
        }

        if let hostPath = MarkdownWikiLinkRewriter.resolvedHostPath(source) {
            return HostFileURL.make(
                filePath: hostPath,
                serverID: serverID,
                serverBaseURL: serverBaseURL,
                workspaceID: workspaceID,
                sessionID: sessionID,
                worktreeId: worktreeId
            )
        }

        if let url = URL(string: source), let scheme = url.scheme, scheme != "file" {
            return nil
        }

        // Relative path — resolve against workspace file API.
        // Source-directory join already happened in the rewriter.
        guard let workspaceID, !workspaceID.isEmpty,
              let baseURL = serverBaseURL else {
            return nil
        }

        return WorkspaceFileURL.make(
            baseURL: baseURL,
            workspaceID: workspaceID,
            filePath: source,
            worktreeId: worktreeId
        )
    }

    // MARK: - Inline Markdown Rendering

    enum MarkdownInlineRenderPiece {
        case attributed(NSAttributedString)
        case table(headers: [[MarkdownInline]], rows: [[[MarkdownInline]]], alignments: [MarkdownTableAlignment?] = [])
    }

    /// Split markdown into text runs and table blocks for hosts that can
    /// mount `NativeTableBlockView` instead of flattening tables to ASCII.
    /// `origin`: the chat whose files the paths in code spans open.
    static func renderMarkdownPieces(
        _ markdown: String,
        defaultTextColor: UIColor,
        palette: ThemePalette,
        linkingPathsFrom origin: MarkdownResourceAccess.Identity = MarkdownResourceAccess.Identity()
    ) -> [MarkdownInlineRenderPiece] {
        let blocks = MarkdownWikiLinkRewriter.linkingPaths(
            in: parseCommonMark(markdown),
            serverID: origin.serverID, workspaceID: origin.workspaceID, sessionID: origin.sessionID
        )
        guard !blocks.isEmpty else {
            return [
                .attributed(NSAttributedString(string: markdown, attributes: [
                    .font: AppFont.messageBody,
                    .foregroundColor: defaultTextColor,
                ]))
            ]
        }

        var pieces: [MarkdownInlineRenderPiece] = []
        let pending = NSMutableAttributedString()
        let paragraphSep = NSAttributedString(string: "\n\n")

        func flushPendingText() {
            guard pending.length > 0 else { return }
            pieces.append(.attributed(NSAttributedString(attributedString: pending)))
            pending.setAttributedString(NSAttributedString())
        }

        func appendAttributed(_ text: NSAttributedString) {
            guard text.length > 0 else { return }
            if pending.length > 0 {
                pending.append(paragraphSep)
            }
            pending.append(text)
        }

        for block in blocks {
            switch block {
            case .table(let headers, let rows, let alignments):
                flushPendingText()
                pieces.append(.table(headers: headers, rows: rows, alignments: alignments))

            case .codeBlock(_, let code):
                let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
                let codeFont = AppFont.monoMedium
                appendAttributed(NSAttributedString(string: trimmed, attributes: [
                    .font: codeFont,
                    .foregroundColor: palette.ui.mdCode,
                    .backgroundColor: palette.ui.bgHighlight,
                ]))

            case .thematicBreak:
                appendAttributed(NSAttributedString(string: "───", attributes: [
                    .foregroundColor: palette.ui.comment,
                    .font: AppFont.messageBody,
                ]))

            default:
                let attributed = attributedString(
                    for: block, palette: palette, defaultTextColor: defaultTextColor
                )
                appendAttributed(NSAttributedString(attributed))
            }
        }
        flushPendingText()
        return pieces
    }

    // MARK: - Block → AttributedString

    private static func attributedString(
        for block: MarkdownBlock,
        palette: ThemePalette,
        defaultTextColor: UIColor? = nil
    ) -> AttributedString {
        switch block {
        case .heading(let level, let inlines):
            let font = AppFont.messageHeading(level: level)
            let color = Self.headingColor(level: level, inlines: inlines, palette: palette)
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.paragraphSpacingBefore = Self.headingSpacingAbove(level: level)

            // Fast path: single text inline heading (common for simple headings).
            if inlines.count == 1, case .text(let string) = inlines[0] {
                let heading = NSAttributedString(string: string, attributes: [
                    .font: font,
                    .foregroundColor: color,
                    .paragraphStyle: paragraphStyle,
                ])
                return AttributedString(heading)
            }

            // Inline code keeps its chip, scaled from the body to the heading
            // as body inline code is.
            let codeFont = AppFont.messageInlineCode
            var style = inlineStyle(palette: palette, font: font, color: color)
            style.codeFont = codeFont.withSize(codeFont.pointSize * font.pointSize / AppFont.messageBody.pointSize)
            style.paragraph = paragraphStyle
            return MarkdownInlineRenderer.attributedString(inlines, style: style)

        case .paragraph(let inlines):
            let bodyFont = AppFont.messageBody
            let bodyColor = defaultTextColor ?? palette.ui.fg
            // Fast path: single text inline (most common paragraph shape).
            if inlines.count == 1, case .text(let string) = inlines[0] {
                var container = AttributeContainer()
                container.uiKit.foregroundColor = bodyColor
                container.uiKit.font = bodyFont
                return AttributedString(string, attributes: container)
            }
            return MarkdownInlineRenderer.attributedString(
                inlines,
                style: inlineStyle(palette: palette, font: bodyFont, color: bodyColor)
            )

        case .blockQuote(let children):
            var result = AttributedString("▎ ")
            result.uiKit.foregroundColor = palette.ui.mdQuoteBorder
            let bodyStart = result.endIndex
            for (i, child) in children.enumerated() {
                if i > 0 { result.append(AttributedString("\n")) }
                result.append(attributedString(for: child, palette: palette, defaultTextColor: defaultTextColor))
            }
            if bodyStart < result.endIndex {
                result[bodyStart..<result.endIndex].uiKit.foregroundColor = palette.ui.mdQuote
            }
            return result

        case .unorderedList(let items):
            return unorderedListAttributedString(
                items: items, palette: palette, defaultTextColor: defaultTextColor, indent: ""
            )

        case .orderedList(let start, let items):
            return orderedListAttributedString(
                items: items, start: start, palette: palette, defaultTextColor: defaultTextColor, indent: ""
            )

        case .taskList(let items):
            var result = AttributedString()
            for (i, item) in items.enumerated() {
                if i > 0 { result.append(AttributedString("\n")) }
                let layout = MarkdownTaskCheckbox.item(
                    checked: item.checked, palette: palette, line: item.sourceLine, isPartial: item.isPartial
                )
                var paragraph = layout.checkbox
                for (j, block) in item.content.enumerated() {
                    if j > 0 {
                        paragraph.setParagraphStyle(j == 1 ? layout.firstParagraph : layout.laterParagraph)
                        result.append(paragraph)
                        paragraph = AttributedString("\n")
                    }
                    // A checked item reads like any other: the box shows the state.
                    let content = attributedString(for: block, palette: palette, defaultTextColor: defaultTextColor)
                    paragraph.append(content)
                }
                paragraph.setParagraphStyle(item.content.count > 1 ? layout.laterParagraph : layout.firstParagraph)
                result.append(paragraph)
            }
            return result

        case .htmlBlock(let html):
            // A line of badges alone parses as an HTML block; it reads as the
            // paragraph it is.
            if let badges = MarkdownBadge.badges(inHTMLBlock: html) {
                return attributedString(
                    for: .paragraph(badges.map { .html($0.markup) }),
                    palette: palette,
                    defaultTextColor: defaultTextColor
                )
            }
            var result = AttributedString(html.trimmingCharacters(in: .whitespacesAndNewlines))
            result.uiKit.font = AppFont.mono
            result.uiKit.foregroundColor = palette.ui.comment
            return result

        case .math(let math, _):
            // Reached only where a block cannot stand alone (a task item):
            // the formula as written.
            var container = AttributeContainer()
            container.uiKit.foregroundColor = defaultTextColor ?? palette.ui.fg
            container.uiKit.font = AppFont.messageBody
            return AttributedString(math.source, attributes: container)

        case .codeBlock, .table, .thematicBreak, .divFence:
            return AttributedString()
        }
    }

    // MARK: - UIFont Helpers

    private static func inlineStyle(palette: ThemePalette, font: UIFont, color: UIColor) -> MarkdownInlineRenderer.Style {
        MarkdownInlineRenderer.Style(
            font: font,
            color: color,
            linkColor: palette.ui.mdLink,
            codeFont: AppFont.messageInlineCode,
            codeColor: palette.ui.mdCode,
            codeBackground: palette.ui.bgHighlight,
            mutedColor: palette.ui.comment,
            palette: palette
        )
    }

    /// An outline heading (one its bullet leads, as every Org heading is) takes
    /// its outline level's colour, like its bullet; any other heading the
    /// Markdown ladder's.
    private static func headingColor(level: Int, inlines: [MarkdownInline], palette: ThemePalette) -> UIColor {
        if case .html(let raw)? = inlines.first,
           let bullet = MarkdownBadge(markup: raw), bullet.shape == .bullet, let outlineLevel = bullet.level {
            return MarkdownBadgeAttachment.outlineColor(level: outlineLevel, palette: palette)
        }
        switch level {
        case 1, 2: return palette.ui.mdHeading
        case 3: return palette.ui.fg
        case 4, 5: return palette.ui.fgDim
        default: return palette.ui.comment
        }
    }

    private static func headingSpacingAbove(level: Int) -> CGFloat {
        switch level {
        case 1: return 20
        case 2: return 16
        case 3: return 12
        case 4: return 8
        default: return 6
        }
    }
}

private extension AttributedString {
    /// Through the attribute dictionary: the typed key needs `Sendable`, which `NSParagraphStyle`
    /// is not (it has a mutable subclass); these styles are built here and never mutated after.
    mutating func setParagraphStyle(_ style: NSParagraphStyle) {
        mergeAttributes(AttributeContainer([.paragraphStyle: style]))
    }
}
