import UIKit

/// Everything the full-screen reader asks about its content, answered per kind
/// in this one file: the body, what Source shows and its toggle title, the
/// Viewing Options family, Copy, Share, the file path, the text a line anchor
/// resolves against, and the kind's name. This is `DocumentFamily`'s shape for
/// every `FullScreenCodeContent` case: `FullScreenCodeViewController` asks and
/// keeps no `switch` over the content, and a new case makes the compiler point
/// at each answer here.
extension FullScreenCodeContent {
    /// The note and retry of a finished call whose row holds only a preview of its output.
    typealias OutputPreview = (note: String, retry: (() -> Void)?)

    @MainActor var outputPreview: OutputPreview? {
        switch self {
        case .terminal(_, _, let trace?, _):
            trace.snapshot.previewNote.map { (note: $0, retry: trace.snapshot.retryPreviewFetch) }
        case .liveSource(let trace, _):
            trace.snapshot.previewNote.map { (note: $0, retry: trace.snapshot.retryPreviewFetch) }
        default:
            nil
        }
    }

    /// The preview note a live-source reader floats over its body: none when the
    /// body, a notebook cell or Markdown document, already carries it without a
    /// retry action (a terminal shows it in its notice line). When a retry is
    /// available, float it so the user can tap to retry from those readers too.
    @MainActor func floatingPreviewNote(showingSource: Bool) -> OutputPreview? {
        guard case .liveSource(let trace, _) = self else { return nil }
        guard let preview = outputPreview else { return nil }
        if preview.retry != nil { return preview }
        switch showingSource ? nil : trace.snapshot.readerContent {
        case .notebook?, .markdown?: return nil
        default: return preview
        }
    }

    /// The file the content was read from, when it names one. A reader uses it to
    /// find the live document behind the bytes.
    var filePath: String? {
        switch self {
        case .code(_, _, let filePath, _),
             .plainText(_, let filePath),
             .html(_, let filePath, _),
             .latex(_, let filePath),
             .orgMode(_, let filePath, _),
             .mermaid(_, let filePath, _),
             .graphviz(_, let filePath):
            return filePath
        case .markdown(_, let filePath, _, _, _):
            return filePath
        case .diff(let document):
            return document.filePath
        case .document(let family):
            return family.filePath
        case .book(let document):
            return document.filePath
        case .thinking, .terminal, .liveSource, .notebook, .markdownTable, .vegaLite:
            return nil
        }
    }

    /// Where the document's links, images, media, and chart data are read:
    /// the origin of the file it came from. Empty for kinds that reference no files.
    var resourceAccess: MarkdownResourceAccess {
        switch self {
        case .markdown(_, _, let resourceAccess, _, _), .orgMode(_, _, let resourceAccess):
            return resourceAccess
        case .code, .plainText, .diff, .html, .thinking, .terminal, .liveSource, .latex, .mermaid, .vegaLite,
             .graphviz, .document, .markdownTable, .book, .notebook:
            return .empty
        }
    }

    /// Stable label for change detection (a live source whose final kind changes).
    var kindName: String {
        switch self {
        case .code: return "code"
        case .plainText: return "plainText"
        case .diff: return "diff"
        case .markdown: return "markdown"
        case .html: return "html"
        case .thinking: return "thinking"
        case .terminal: return "terminal"
        case .liveSource: return "liveSource"
        case .latex: return "latex"
        case .orgMode: return "orgMode"
        case .mermaid: return "mermaid"
        case .vegaLite: return "vegaLite"
        case .graphviz: return "graphviz"
        case .document(let family): return family.kindName
        case .markdownTable: return "markdownTable"
        case .notebook: return "notebook"
        case .book: return "book"
        }
    }

    /// Viewing Options family of the body this content shows; nil when the body
    /// ignores reader preferences, so the reader offers no Viewing Options.
    @MainActor
    var readerFamily: FullScreenReaderContentFamily? {
        switch self {
        case .markdown, .thinking, .orgMode:
            return .markdown
        case .markdownTable:
            return .table
        case .code, .graphviz:
            return .code
        case .plainText:
            return .source
        case .diff:
            return .diff
        case .terminal:
            return .terminal
        case .html:
            return .html
        case .latex:
            return .renderedDocument
        case .mermaid, .vegaLite:
            // Rendered diagrams ignore reader preferences; Source uses `.code`.
            return nil
        case .document(let family):
            return family.readerFamily
        case .notebook:
            // A code cell and its printed output read like code.
            return .code
        case .book:
            // A chapter is Markdown in the reader body, so text size applies.
            return .markdown
        case .liveSource(let trace, let showsSource):
            let reading = trace.snapshot.readerContent
            return (showsSource ? reading.sourceContent(completeRaw: nil) ?? reading : reading).readerFamily
        }
    }

    // MARK: - Large files

    /// Largest Markdown, Org, LaTeX, Mermaid, HTML, or table/map document the
    /// reader formats when it opens. Formatting costs time and memory that grow
    /// with the text: on an iPhone simulator a 1 MB Markdown file took 1.5 s to
    /// first paint and a 1 MB Org file 1.9 s, at 8 to 10 times the file in
    /// memory; 10 MB of Markdown took 6 s. Plain text paints 100 MB in a quarter
    /// of a second.
    static let formattedTextByteLimit = 1_000_000
    /// Largest source file the reader highlights when it opens. 10 MB of JSONL
    /// took 2.1 s to first paint and 25 MB 10.6 s.
    static let highlightedCodeByteLimit = 5_000_000
    /// Largest CSV/TSV file the reader opens directly as a virtualized table.
    /// Indexed UTF-8 parsing runs off the main thread with bounded memory (~1×
    /// raw bytes + 16 bytes/row), so 20,000+ row tables open smoothly.
    static let tableTextByteLimit = 50_000_000

    /// The text formatting or highlighting would draw, for the kinds that
    /// have a limit.
    private var formattableText: String? {
        switch self {
        case .markdown(let text, _, _, let rawText, _): rawText ?? text
        case .orgMode(let text, _, _), .latex(let text, _), .mermaid(let text, _, _), .html(let text, _, _),
             .code(let text, _, _, _):
            text
        case .document(let family): family.isBinary ? nil : family.text
        case .plainText, .diff, .thinking, .terminal, .liveSource, .graphviz, .markdownTable, .book, .notebook, .vegaLite:
            nil
        }
    }

    /// True for a file too large to format or highlight when it opens: the
    /// reader starts on its plain text (`sourceContent`), says why, and its
    /// toggle formats it anyway.
    var opensPlain: Bool {
        guard let text = formattableText else { return false }
        let limit: Int = switch self {
        case .code: Self.highlightedCodeByteLimit
        case .document(let family): family.formattedTextByteLimit
        default: Self.formattedTextByteLimit
        }
        return text.utf8.count > limit
    }

    /// What the content reads as now: a live source's current kind, its final
    /// content once done; every other kind itself.
    @MainActor
    var readingContent: FullScreenCodeContent {
        if case .liveSource(let trace, _) = self { return trace.snapshot.readerContent }
        return self
    }

    /// True while a live source streams.
    @MainActor
    var isStreamingSource: Bool {
        if case .liveSource(let trace, _) = self { return !trace.snapshot.isDone }
        return false
    }

    /// What the body shows: the content, or its Source when the person toggled
    /// it. A live source keeps following its trace until it finishes.
    @MainActor
    func bodyContent(showingSource: Bool, completeRaw: String?) -> FullScreenCodeContent {
        if case .liveSource(let trace, _) = self, !trace.snapshot.isDone {
            return .liveSource(trace, showsSource: showingSource)
        }
        let reading = readingContent
        guard showingSource else { return reading }
        return reading.sourceContent(completeRaw: completeRaw) ?? reading
    }

    /// The stored preferences of `readerFamily`, or the defaults.
    @MainActor
    var readerPreferences: FullScreenReaderPreferences {
        guard let readerFamily else { return FullScreenReaderPreferences() }
        return FullScreenReaderPreferencesStore.shared.preferences(for: readerFamily)
    }

    /// What the reader shows when the person toggles to Source; nil when the
    /// content has no Source toggle. `completeRaw` is a Markdown tool output's
    /// whole raw text once its sidecar has loaded.
    @MainActor
    func sourceContent(completeRaw: String?) -> FullScreenCodeContent? {
        if opensPlain, let text = formattableText {
            return .plainText(content: text, filePath: filePath)
        }
        switch self {
        case .markdown(let text, let filePath, _, let rawText, _):
            return .plainText(content: completeRaw ?? rawText ?? text, filePath: filePath)
        case .html(let text, let filePath, _):
            return .code(content: text, language: "html", filePath: filePath, startLine: 1)
        case .diff(let document):
            guard Self.isHTMLFilePath(document.filePath) else { return nil }
            return .html(
                content: document.reconstructedNewSideText,
                filePath: document.filePath,
                pageContext: document.htmlPageContext
            )
        case .latex(let text, let filePath):
            return .code(content: text, language: "latex", filePath: filePath, startLine: 1)
        case .orgMode(let text, let filePath, _):
            return .code(content: text, language: "org", filePath: filePath, startLine: 1)
        case .mermaid(let text, let filePath, _):
            return .code(content: text, language: "mermaid", filePath: filePath, startLine: 1)
        case .vegaLite(let document):
            return .code(content: document.source, language: "json", filePath: nil, startLine: 1)
        case .document(let family):
            return family.sourceContent
        case .liveSource(let trace, _):
            return trace.snapshot.readerContent.sourceContent(completeRaw: completeRaw)
        case .code, .plainText, .thinking, .terminal, .graphviz, .notebook, .book, .markdownTable:
            return nil
        }
    }

    /// The Source toggle's title: the mode it switches to. Nil exactly when
    /// `sourceContent` is.
    @MainActor
    func sourceToggleTitle(showingSource: Bool) -> String? {
        if opensPlain {
            guard showingSource else { return String(localized: "Plain Text") }
            if case .code = self { return String(localized: "Highlight Anyway") }
            return String(localized: "Format Anyway")
        }
        switch self {
        case .markdown(_, _, _, let rawText, _):
            if rawText != nil { return showingSource ? String(localized: "Rendered") : String(localized: "Raw") }
            return showingSource ? String(localized: "Reader") : String(localized: "Source")
        case .html:
            return showingSource ? String(localized: "Preview") : String(localized: "Source")
        case .diff(let document):
            guard Self.isHTMLFilePath(document.filePath) else { return nil }
            return showingSource ? String(localized: "Diff") : String(localized: "Render")
        case .latex, .orgMode, .mermaid, .vegaLite:
            return showingSource ? String(localized: "Rendered") : String(localized: "Source")
        case .document(let family):
            return family.sourceToggleTitle(showingSource: showingSource)
        case .liveSource(let trace, _):
            return trace.snapshot.readerContent.sourceToggleTitle(showingSource: showingSource)
        case .code, .plainText, .thinking, .terminal, .graphviz, .notebook, .book, .markdownTable:
            return nil
        }
    }

    /// Copy's text. A diff copies its named copy text (often a unified patch),
    /// never the reconstructed new side; terminal output copies without ANSI.
    @MainActor
    func copyText(showingSource: Bool, completeRaw: String?) -> String {
        switch self {
        case .code(let text, _, _, _), .plainText(let text, _), .html(let text, _, _),
             .latex(let text, _), .orgMode(let text, _, _), .mermaid(let text, _, _), .graphviz(let text, _):
            return text
        case .diff(let document):
            return document.copyText
        case .vegaLite(let document):
            return document.source
        case .markdown(let text, _, _, let rawText, _):
            return showingSource ? (completeRaw ?? rawText ?? text) : text
        case .thinking(let text, let trace):
            return trace?.snapshot.text ?? text
        case .terminal(let text, _, let trace, _):
            return ANSIParser.strip(trace?.snapshot.output ?? text)
        case .liveSource(let trace, _):
            return trace.snapshot.readerContent.copyText(showingSource: showingSource, completeRaw: completeRaw)
        case .document(let family):
            return family.text
        case .markdownTable(let document):
            return document.text(.markdown)
        case .notebook(let plan):
            return plan.readerText
        case .book:
            // The body's chapter is what Copy copies (`ReaderBody.liveCopyText`).
            return ""
        }
    }

    /// Share's payload; nil for a book, whose Share is its archive, which only
    /// the file viewer that read it holds (its host offer).
    @MainActor
    func shareableContent(showingSource: Bool, completeRaw: String?) -> FileShareService.ShareableContent? {
        switch self {
        case .mermaid(let text, let filePath, _): return .mermaid(text, fileName: filePath)
        case .vegaLite(let document): return .vegaLite(document)
        case .latex(let text, let filePath): return .latex(text, fileName: filePath)
        case .markdown(let text, let filePath, let resourceAccess, let rawText, _):
            if showingSource, let raw = completeRaw ?? rawText { return .plainText(raw, fileName: filePath) }
            return .markdown(
                text,
                fileName: filePath,
                sourceFilePath: filePath,
                resourceAccess: resourceAccess
            )
        case .orgMode(let text, let filePath, let resourceAccess):
            return .orgMode(
                text,
                fileName: filePath,
                documentPath: filePath,
                resourceAccess: resourceAccess
            )
        case .html(let text, let filePath, let pageContext):
            return .html(text, fileName: filePath, pageContext: pageContext)
        case .graphviz(let text, let filePath): return .code(text, language: "dot", fileName: filePath)
        case .document(let family): return family.shareableContent(fileName: family.filePath)
        case .markdownTable(let document): return .plainText(document.text(.tsv), fileName: "table.tsv")
        case .code(let text, let lang, let filePath, _): return .code(text, language: lang, fileName: filePath)
        case .plainText(let text, let filePath): return .plainText(text, fileName: filePath)
        case .thinking(let text, let trace):
            return .plainText(trace?.snapshot.text ?? text)
        case .terminal(let text, _, let trace, _):
            return .plainText(trace?.snapshot.output ?? text)
        case .diff(let document):
            // Copy text is a unified patch, not the source file. Never keep
            // the original suffix (Foo.swift) or Save to Files can overwrite it.
            guard let path = document.filePath, !path.isEmpty else {
                return .plainText(document.copyText)
            }
            let diffName = FileShareService.exportFileName(
                originalFileName: path,
                genericBase: "diff",
                ext: "diff"
            )
            return .plainText(document.copyText, fileName: diffName)
        case .liveSource(let trace, _):
            return trace.snapshot.readerContent.shareableContent(showingSource: showingSource, completeRaw: completeRaw)
        case .notebook(let plan):
            return .plainText(plan.readerText)
        case .book:
            return nil
        }
    }

    /// Where `anchor` lands in this content. A diff resolves against its
    /// reconstructed new side, never its copy text.
    @MainActor
    func lineAnchorResolution(for anchor: SourceLineAnchor) -> SourceLineAnchorResolution {
        let text: String
        var firstLine = 1
        switch self {
        case .code(let content, _, _, let startLine):
            text = content
            firstLine = startLine
        case .plainText(let content, _),
             .markdown(let content, _, _, _, _),
             .html(let content, _, _),
             .latex(let content, _),
             .orgMode(let content, _, _),
             .mermaid(let content, _, _),
             .graphviz(let content, _),
             .thinking(let content, _),
             .terminal(let content, _, _, _):
            text = content
        case .document(let family):
            text = family.text
        case .vegaLite(let document):
            text = document.source
        case .markdownTable(let document):
            text = document.text(.markdown)
        case .notebook(let plan):
            text = plan.readerText
        case .book:
            text = ""
        case .diff(let document):
            text = document.reconstructedNewSideText
        case .liveSource(let trace, _):
            return trace.snapshot.readerContent.lineAnchorResolution(for: anchor)
        }
        return anchor.resolution(fileContent: text, firstFileLine: firstLine)
    }

    /// A diff of an HTML file renders it; `ReaderBarAction.available` and the
    /// source toggle read this.
    static func isHTMLFilePath(_ filePath: String?) -> Bool {
        guard let filePath else { return false }
        let ext = (filePath as NSString).pathExtension.lowercased()
        return ext == "html" || ext == "htm"
    }

    // MARK: - Body

    /// The body the reader installs for this content.
    @MainActor
    func makeFullScreenBody(_ context: ReaderBodyContext) -> any ReaderBody {
        let themeID = context.themeID
        let palette = themeID.palette
        let router = context.selection?.dispatcher
        switch self {
        case .code(let text, let language, let filePath, let startLine):
            return NativeFullScreenCodeBody(
                content: text,
                language: language,
                startLine: startLine,
                palette: palette,
                readerPreferences: readerPreferences,
                themeID: themeID,
                reviewCommentSelectionRouter: router,
                reviewCommentSourceContext: context.sourceContext(
                    surface: .fullScreenCode,
                    filePath: filePath,
                    languageHint: language
                ),
                lineAnchor: context.lineAnchor,
                focusLineAnchor: context.focusLineAnchor
            )
        case .plainText(let text, let filePath):
            return NativeFullScreenSourceBody(
                content: text,
                isStreaming: false,
                palette: palette,
                readerPreferences: readerPreferences,
                reviewCommentSelectionRouter: router,
                reviewCommentSourceContext: context.sourceContext(
                    surface: .fullScreenSource,
                    filePath: filePath
                ),
                lineAnchor: context.lineAnchor,
                focusLineAnchor: context.focusLineAnchor
            )
        case .diff(let document):
            return NativeFullScreenDiffBody(
                document: document,
                palette: palette,
                readerPreferences: readerPreferences,
                reviewCommentSelectionRouter: router,
                reviewCommentSourceContext: context.sourceContext(
                    surface: .fullScreenDiff,
                    filePath: document.filePath
                )
            )
        case .markdown(let text, let filePath, let resourceAccess, _, _):
            let body = NativeFullScreenMarkdownBody(
                content: text,
                themeID: themeID,
                palette: palette,
                reviewCommentSelectionRouter: router,
                reviewCommentSourceContext: context.sourceContext(
                    surface: .fullScreenMarkdown,
                    filePath: filePath
                ),
                resourceAccess: resourceAccess,
                sourceFilePath: filePath,
                taskEditing: context.taskEditing,
                headingAnchor: context.headingAnchor,
                headingNotice: context.headingNotice,
                centersReadingColumn: true,
                lineAnchor: context.lineAnchor,
                focusLineAnchor: context.focusLineAnchor,
                readerPreferences: readerPreferences,
                perfSurface: .fullScreenMarkdown
            )
            body.accessibilityIdentifier = "full-screen.markdown.body"
            return body
        case .html(let text, let filePath, let pageContext):
            return Self.makeHTMLBody(text: text, filePath: filePath, pageContext: pageContext, context)
        case .thinking(let text, let trace):
            let displayedText = trace?.snapshot.text ?? text
            guard let trace, !trace.snapshot.isDone else {
                // The completed trace reads as Markdown.
                return NativeFullScreenMarkdownBody(
                    content: displayedText,
                    themeID: themeID,
                    palette: palette,
                    reviewCommentSelectionRouter: router,
                    reviewCommentSourceContext: context.sourceContext(
                        surface: .fullScreenThinking,
                        fallbackSourceLabel: String(localized: "Thinking")
                    ),
                    readerPreferences: readerPreferences,
                    perfSurface: .fullScreenThinking
                )
            }
            let body = NativeFullScreenThinkingBody(
                content: displayedText,
                palette: palette,
                readerPreferences: readerPreferences,
                reviewCommentSelectionRouter: router,
                reviewCommentSourceContext: context.sourceContext(
                    surface: .fullScreenThinking,
                    fallbackSourceLabel: String(localized: "Thinking")
                )
            )
            // Once finished (and the person stops scrolling), the rebuilt body
            // reads the trace as Markdown at the same position.
            context.follow(trace, from: body) { [weak body] snapshot, rebuild in
                body?.apply(snapshot, rebuild: rebuild)
            }
            return body
        case .terminal(let text, let command, let trace, let sidecarSource):
            let snapshot = trace?.snapshot
            let body = NativeFullScreenTerminalBody(
                content: snapshot?.output ?? text,
                command: snapshot?.command ?? command,
                isStreaming: snapshot?.isDone == false,
                palette: palette,
                readerPreferences: readerPreferences,
                reviewCommentSelectionRouter: router,
                reviewCommentSourceContext: context.sourceContext(
                    surface: .fullScreenTerminal,
                    fallbackSourceLabel: command
                ),
                sidecarSource: sidecarSource ?? (snapshot?.isDone == true ? snapshot?.sidecarSource : nil)
            )
            if let trace, !trace.snapshot.isDone {
                body.showPreviewNote(of: trace.snapshot)
                context.follow(trace, from: body) { [weak body] snapshot, _ in
                    body?.apply(snapshot)
                }
            }
            return body
        case .liveSource(let trace, let showsSource):
            // The reader builds from `bodyContent`, which hands a finished
            // source over as its final content with the loaded raw text; this
            // branch only keeps the case total, so it has no raw text to pass.
            guard !trace.snapshot.isDone else {
                return bodyContent(showingSource: showsSource, completeRaw: nil).makeFullScreenBody(context)
            }
            return Self.makeStreamingSourceBody(trace, showsSource: showsSource, context)
        case .latex(let text, let filePath):
            return NativeFullScreenRenderedDocumentBody(
                content: .latex(text),
                themeID: themeID,
                palette: palette,
                readerPreferences: readerPreferences,
                reviewCommentSelectionRouter: router,
                reviewCommentSourceContext: context.sourceContext(
                    surface: .fullScreenCode,
                    filePath: filePath,
                    languageHint: "latex"
                )
            )
        case .orgMode(let text, let filePath, let resourceAccess):
            let body = NativeFullScreenMarkdownBody(
                content: text,
                sourceFormat: .orgMode,
                themeID: themeID,
                palette: palette,
                reviewCommentSelectionRouter: router,
                reviewCommentSourceContext: context.sourceContext(
                    surface: .fullScreenMarkdown,
                    filePath: filePath,
                    languageHint: "org"
                ),
                resourceAccess: resourceAccess,
                sourceFilePath: filePath,
                taskEditing: context.taskEditing,
                orgFolds: context.orgFolds,
                headingAnchor: context.headingAnchor,
                headingNotice: context.headingNotice,
                centersReadingColumn: true,
                readerPreferences: readerPreferences,
                perfSurface: .fullScreenMarkdown
            )
            body.accessibilityIdentifier = "full-screen.org-mode.body"
            return body
        case .mermaid(let text, let filePath, let layoutWidth):
            return NativeFullScreenRenderedDocumentBody(
                content: .mermaid(text, layoutWidth: layoutWidth),
                themeID: themeID,
                palette: palette,
                readerPreferences: readerPreferences,
                reviewCommentSelectionRouter: router,
                reviewCommentSourceContext: context.sourceContext(
                    surface: .fullScreenCode,
                    filePath: filePath,
                    languageHint: "mermaid"
                )
            )
        case .vegaLite(let document):
            return NativeFullScreenRenderedDocumentBody(
                content: .vegaLite(document),
                themeID: themeID,
                palette: palette,
                readerPreferences: readerPreferences,
                reviewCommentSelectionRouter: nil,
                reviewCommentSourceContext: nil
            )
        case .graphviz(let text, let filePath):
            return NativeFullScreenCodeBody(
                content: text,
                language: "dot",
                startLine: 1,
                palette: palette,
                readerPreferences: readerPreferences,
                themeID: themeID,
                reviewCommentSelectionRouter: router,
                reviewCommentSourceContext: context.sourceContext(
                    surface: .fullScreenCode,
                    filePath: filePath,
                    languageHint: "dot"
                ),
                lineAnchor: context.lineAnchor,
                focusLineAnchor: context.focusLineAnchor
            )
        case .document(let family):
            return family.makeFullScreenBody(palette: palette, readerPreferences: readerPreferences)
        case .markdownTable(let document):
            return MarkdownTableReaderBody(
                document: document,
                palette: palette,
                readerPreferences: readerPreferences,
                reviewCommentSelectionRouter: router,
                reviewCommentSourceContext: context.sourceContext(surface: .fullScreenMarkdown)
            )
        case .book(let document):
            let body = BookReaderBody(
                document: document,
                themeID: themeID,
                palette: palette,
                readerPreferences: readerPreferences,
                reviewCommentSelectionRouter: router,
                reviewCommentSourceContext: context.sourceContext(
                    surface: .fullScreenMarkdown,
                    filePath: document.filePath
                )
            )
            body.accessibilityIdentifier = "fullScreen.book"
            return body
        case .notebook(let plan):
            return Self.makeNotebookBody(plan, isStreaming: false, context)
        }
    }

    @MainActor
    private static func makeNotebookBody(
        _ plan: NotebookCellPlan,
        isStreaming: Bool,
        _ context: ReaderBodyContext
    ) -> NotebookReaderBody {
        let router = context.selection?.dispatcher
        return NotebookReaderBody(
            plan: plan,
            selection: .init(
                router: router,
                code: context.sourceContext(surface: .fullScreenCode, languageHint: plan.sources.first?.language),
                output: context.sourceContext(surface: .fullScreenSource),
                markdown: context.sourceContext(surface: .fullScreenMarkdown)
            ),
            palette: context.themeID.palette,
            readerPreferences: Self.notebook(plan).readerPreferences,
            isStreaming: isStreaming
        )
    }

    @MainActor
    private static func makeHTMLBody(
        text: String,
        filePath: String?,
        pageContext: SandboxWebPageContext?,
        _ context: ReaderBodyContext
    ) -> HTMLRenderView {
        let view = HTMLRenderView(
            htmlString: text,
            reviewCommentRouter: context.selection?.dispatcher,
            sourceContext: context.sourceContext(surface: .fullScreenSource, filePath: filePath),
            pageContext: pageContext ?? .entryOnly(filePath: filePath)
        )
        view.backgroundColor = context.themeID.palette.ui.bgDark
        view.applyReaderPreferences(Self.html(content: text, filePath: filePath).readerPreferences)
        return view
    }

    /// A streaming file's body: live Markdown and HTML render as they grow,
    /// anything else (or Source) shows the text so far. Each takes the trace's
    /// news in place and asks for a rebuild once it finishes or changes kind;
    /// live Markdown instead hands itself over to the finished reader.
    @MainActor
    private static func makeStreamingSourceBody(
        _ trace: ReaderTrace<SourceSnapshot>,
        showsSource: Bool,
        _ context: ReaderBodyContext
    ) -> any ReaderBody {
        let snapshot = trace.snapshot
        let router = context.selection?.dispatcher
        let reading = snapshot.readerContent
        switch showsSource ? nil : reading {
        case .notebook(let plan)?:
            let body = makeNotebookBody(plan, isStreaming: true, context)
            // The finished cell is painted in place, so the reading position
            // and the tail the reader was following stay put.
            context.follow(trace, from: body, refreshingChrome: true) { [weak body] snapshot, rebuild in
                guard case .notebook(let plan) = snapshot.readerContent else {
                    rebuild(nil)
                    return
                }
                body?.update(plan, isStreaming: !snapshot.isDone)
            }
            return body
        case .markdown(let text, let filePath, let resourceAccess, _, _)?:
            let body = NativeMutableFullScreenMarkdownBody(
                content: text,
                isStreaming: true,
                themeID: context.themeID,
                palette: context.themeID.palette,
                reviewCommentSelectionRouter: router,
                reviewCommentSourceContext: context.sourceContext(surface: .fullScreenMarkdown, filePath: filePath),
                resourceAccess: resourceAccess,
                sourceFilePath: filePath,
                readerPreferences: reading.readerPreferences,
                perfSurface: .fullScreenMarkdown
            )
            context.follow(trace, from: body, refreshingChrome: true) { [weak body] snapshot, rebuild in
                guard let body else { return }
                guard case .markdown(let text, let filePath, let resourceAccess, _, _) = snapshot.readerContent else {
                    rebuild(nil)
                    return
                }
                body.update(
                    content: text,
                    isStreaming: !snapshot.isDone,
                    reviewCommentSelectionRouter: router,
                    reviewCommentSourceContext: context.sourceContext(surface: .fullScreenMarkdown, filePath: filePath),
                    resourceAccess: resourceAccess,
                    sourceFilePath: filePath
                )
            }
            return body
        case .html(let text, let filePath, let pageContext)?:
            let body = makeHTMLBody(text: text, filePath: filePath, pageContext: pageContext, context)
            context.follow(trace, from: body, refreshingChrome: true) { [weak body] snapshot, rebuild in
                guard !snapshot.isDone, case .html(let text, _, _) = snapshot.readerContent else {
                    rebuild(nil)
                    return
                }
                body?.load(text)
            }
            return body
        default:
            let body = NativeFullScreenSourceBody(
                content: snapshot.text,
                isStreaming: true,
                palette: context.themeID.palette,
                // HTML's Source reads as code; the family Viewing Options edits.
                readerPreferences: Self.liveSource(trace, showsSource: showsSource).readerPreferences,
                reviewCommentSelectionRouter: router,
                reviewCommentSourceContext: context.sourceContext(surface: .fullScreenSource, filePath: snapshot.filePath)
            )
            context.follow(trace, from: body, refreshingChrome: true) { [weak body] snapshot, rebuild in
                guard !snapshot.isDone, showsSource || snapshot.readerContent.kindName == reading.kindName else {
                    rebuild(nil)
                    return
                }
                body?.update(content: snapshot.text, isStreaming: true)
            }
            return body
        }
    }
}

/// What a body needs from the reader that is not in its content.
@MainActor
struct ReaderBodyContext {
    let themeID: ThemeID
    let selection: ReviewCommentSelectionContext?
    let lineAnchor: SourceLineAnchor?
    /// False when a restored reading position outranks the line anchor.
    let focusLineAnchor: Bool
    /// A heading an Org or Markdown body scrolls to once it has drawn.
    let headingAnchor: ReaderHeadingAnchor?
    let headingNotice: (@MainActor @Sendable (String) -> Void)?
    /// Set when the reader's owner can save the document: Markdown and Org
    /// bodies then draw working task controls.
    let taskEditing: ReaderTaskEditing?
    /// Where an Org body keeps its folds between readers of the same file.
    let orgFolds: OrgFoldMemory?
    /// Keeps the trace observation of the body being built; the reader ends it
    /// when that body leaves.
    let adoptTrace: (ReaderTraceToken) -> Void
    /// Rebuilds the reader's body from its content, restoring the reading
    /// position, while `body` is still the installed one.
    let rebuild: (_ body: any ReaderBody, _ intent: FullScreenMarkdownViewportIntent?) -> Void
    /// Re-reads the chrome (Source title, Viewing Options) from the content
    /// while `body` is still installed; a rebuild already refreshed it.
    let refreshChrome: (_ body: any ReaderBody) -> Void

    /// Feeds `trace`'s news to `body` through `apply`, which shows each snapshot
    /// in place or calls `rebuild` once the trace has outgrown the body: at once,
    /// or later, after the person stops scrolling.
    func follow<Snapshot>(
        _ trace: ReaderTrace<Snapshot>,
        from body: any ReaderBody,
        refreshingChrome: Bool = false,
        apply: @escaping (_ snapshot: Snapshot, _ rebuild: @escaping (FullScreenMarkdownViewportIntent?) -> Void) -> Void
    ) {
        let rebuild = self.rebuild
        let rebuildBody: (FullScreenMarkdownViewportIntent?) -> Void = { [weak body] intent in
            guard let body else { return }
            rebuild(body, intent)
        }
        let refreshChrome = refreshingChrome ? self.refreshChrome : nil
        adoptTrace(trace.observe { [weak body] snapshot in
            apply(snapshot, rebuildBody)
            if let body { refreshChrome?(body) }
        })
    }

    /// The comment source for a selection in the body, or nil without a
    /// comment route.
    func sourceContext(
        surface: ReviewCommentSurfaceKind,
        filePath: String? = nil,
        languageHint: String? = nil,
        fallbackSourceLabel: String? = nil
    ) -> ReviewCommentSourceContext? {
        guard let selection else { return nil }
        return selection.sourceContextIgnoringSurfaceOverride(
            surface: surface,
            sourceLabel: selection.sourceLabel ?? fallbackSourceLabel,
            filePath: filePath,
            languageHint: languageHint
        )
    }
}

extension SourceSnapshot {
    /// What a live source shows now: its final content once done; while it
    /// streams, the final kind (Markdown, HTML) over the text so far, or the
    /// running call's notebook cell, built from the same row; otherwise plain
    /// text.
    var readerContent: FullScreenCodeContent {
        guard let finalContent else {
            return .plainText(content: text, filePath: filePath)
        }
        if isDone {
            return finalContent
        }
        switch finalContent {
        case .markdown(_, let finalPath, let resourceAccess, let rawText, let sidecarSource):
            return .markdown(
                content: text,
                filePath: finalPath ?? filePath,
                resourceAccess: resourceAccess, rawText: rawText, sidecarSource: sidecarSource
            )
        case .html(_, let finalPath, let pageContext):
            return .html(content: text, filePath: finalPath ?? filePath, pageContext: pageContext)
        case .notebook:
            return finalContent
        default:
            return .plainText(content: text, filePath: filePath)
        }
    }
}
