import UIKit

/// Lines-first payload for a completed full-screen tool diff.
///
/// `lines` are the only diff authority. `copyText` is clipboard, share, and
/// initial selectable text (often a unified patch). HTML render and line-anchor
/// notices use `reconstructedNewSideText`, never `copyText`.
struct ToolDiffDocument: Sendable {
    let lines: [DiffLine]
    let filePath: String?
    let copyText: String
    /// Hosted page folder context for rendering an `.html` diff's new side.
    var htmlPageContext: SandboxWebPageContext? = nil

    var reconstructedNewSideText: String {
        lines
            .filter { $0.kind != .removed }
            .map { $0.text }
            .joined(separator: "\n")
    }
}

/// What the full-screen reader shows. Each case's answers to the reader's
/// questions (body, Source, Copy, Share, Viewing Options) live in
/// `Reader/FullScreenCodeContent+Reader.swift`.
indirect enum FullScreenCodeContent {
    case code(content: String, language: String?, filePath: String?, startLine: Int)
    case plainText(content: String, filePath: String?)
    case diff(ToolDiffDocument)
    case markdown(content: String, filePath: String?, resourceAccess: MarkdownResourceAccess = .empty, rawText: String? = nil, sidecarSource: ToolOutputSidecarWindowSource? = nil)
    case html(content: String, filePath: String?, pageContext: SandboxWebPageContext? = nil)
    case thinking(content: String, trace: ReaderTrace<ThinkingSnapshot>? = nil)
    case terminal(
        content: String,
        command: String?,
        trace: ReaderTrace<TerminalSnapshot>? = nil,
        sidecarSource: ToolOutputSidecarWindowSource? = nil
    )
    /// A file a running tool is still writing. `showsSource` is the reader's
    /// Source toggle while it streams: the text so far, whatever its final kind.
    case liveSource(ReaderTrace<SourceSnapshot>, showsSource: Bool = false)

    // Document renderers
    case latex(content: String, filePath: String?)
    /// An Org file reads through the Markdown body, so its links, images, media,
    /// and chart data resolve through `resourceAccess` like a Markdown file's.
    case orgMode(content: String, filePath: String?, resourceAccess: MarkdownResourceAccess = .empty)
    /// `layoutWidth` is the width chat laid the diagram out for, so full
    /// screen shows that same layout; nil (a file opened on its own) lays it
    /// out once for full screen's width.
    case mermaid(content: String, filePath: String?, layoutWidth: CGFloat? = nil)
    /// A Vega-Lite chart with its data already read, opened from its card.
    case vegaLite(VegaLiteChartDocument)
    case graphviz(content: String, filePath: String?)
    /// CSV/TSV table or GeoJSON/TopoJSON map; its `NativeDocumentRenderer` owns the per-kind behavior.
    case document(DocumentFamily)
    /// A table from Markdown, opened from its card: the same table view, with
    /// every row and the whole screen (`MarkdownTableReaderBody`).
    case markdownTable(MarkdownTableDocument)
    /// A downloaded EPUB book. One chapter at a time, with the book's table of
    /// contents and saved position; `BookReaderBody` owns chapter navigation.
    case book(EPUBReaderDocument)
    /// Notebook cell. The reader wraps the same view.
    case notebook(NotebookCellPlan)

    /// Content for raw text read from `filePath`, as its format's renderer
    /// (`RendererRegistry`) reads it. `resourceAccess` is where a Markdown or
    /// Org file's images, media, links, and chart data are read; other
    /// formats ignore it.
    static func fromText(
        _ text: String,
        filePath: String?,
        resourceAccess: MarkdownResourceAccess = .empty
    ) -> Self {
        let format = ContentFormat(path: filePath, content: text)
        return RendererRegistry.renderer(for: format.family).readerContent(
            text: text,
            filePath: filePath,
            format: format,
            resourceAccess: resourceAccess
        )
    }
}
