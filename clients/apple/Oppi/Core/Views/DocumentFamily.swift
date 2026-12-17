import UIKit

/// A file the app renders natively as a document instead of text or Markdown:
/// a CSV/TSV table or a GeoJSON/TopoJSON map. It carries the file's source text,
/// optional path and format, and the `NativeDocumentRenderer` that
/// `RendererRegistry` names for the format's family; every question the tool
/// row, the full-screen reader and export ask goes to that renderer's static
/// hooks with this document.
///
/// Callers hold a `DocumentFamily` (as `ToolExpandedContent.document` or
/// `FullScreenCodeContent.document`) and ask it for facts, views or export
/// content; none of them branches on the format.
///
/// The rendered-fence path (Mermaid, maps, LaTeX in assistant Markdown) does not
/// go through this type: its segments load, measure and update through their own
/// per-fence lifecycles.
struct DocumentFamily: Equatable {
    let text: String
    /// Raw bytes for binary document formats (such as Garmin FIT); nil for text formats.
    let rawData: Data?
    let filePath: String?
    /// The format's row: comes from whoever knows it (the file's path or
    /// sniffed content, a fence's language), never from `filePath` alone, since
    /// a fence or a source embed has none.
    let format: FormatID
    /// The renderer `RendererRegistry` names for the format's family.
    let renderer: any NativeDocumentRenderer.Type

    /// The document `text` of `format` renders as, or nil when its family's
    /// renderer does not draw that format natively from text (including binary
    /// formats like FIT, which must be opened from raw bytes via `init?(data:)`).
    init?(text: String, filePath: String?, format: ContentFormat) {
        guard let id = format.id,
              let renderer = RendererRegistry.renderer(for: format.family) as? any NativeDocumentRenderer.Type,
              renderer.renders(id),
              !renderer.isBinary(id) else { return nil }
        self.text = text
        self.rawData = nil
        self.filePath = filePath
        self.format = id
        self.renderer = renderer
    }

    /// A document initialized from raw bytes (used for binary geo formats such
    /// as Garmin FIT, or embedded files loaded as `Data`).
    init?(data: Data, filePath: String?, format: ContentFormat) {
        guard let id = format.id,
              let renderer = RendererRegistry.renderer(for: format.family) as? any NativeDocumentRenderer.Type,
              renderer.renders(id) else { return nil }
        let binary = renderer.isBinary(id)
        self.text = binary ? "" : String(decoding: data, as: UTF8.self)
        self.rawData = binary ? data : nil
        self.filePath = filePath
        self.format = id
        self.renderer = renderer
    }

    /// True when the document's format is binary (no UTF-8 source text to show or copy).
    var isBinary: Bool {
        renderer.isBinary(format)
    }

    /// The format names the renderer, so equal formats have the same one.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.format == rhs.format
            && lhs.text == rhs.text
            && lhs.rawData == rhs.rawData
            && lhs.filePath == rhs.filePath
    }

    /// Stable label for change detection and perf telemetry.
    var kindName: String { renderer.kindName }

    // MARK: - Tool row traits

    /// What the expanded tool row needs to know about a hosted document. Every
    /// family scrolls itself inside the capped viewport, takes tap/pinch
    /// activation and opens full screen, so only the height floor varies.
    struct InlineTraits: Equatable {
        /// Smallest height the hosted view may measure to inside the capped viewport.
        let minViewportHeight: CGFloat
    }

    var inline: InlineTraits {
        InlineTraits(minViewportHeight: renderer.minInlineViewportHeight)
    }

    // MARK: - Full-screen reader traits

    /// Content the reader shows when the user toggles to Source; nil for binary formats.
    var sourceContent: FullScreenCodeContent? { renderer.sourceContent(of: self) }

    func sourceToggleTitle(showingSource: Bool) -> String? {
        renderer.sourceToggleTitle(of: self, showingSource: showingSource)
    }

    /// Reader-preference family; nil when the rendered view ignores preferences.
    var readerFamily: FullScreenReaderContentFamily? { renderer.readerFamily }

    /// Largest UTF-8 text size this family opens rendered before falling back to plain text.
    var formattedTextByteLimit: Int { renderer.formattedTextByteLimit }

    // MARK: - Export

    func shareableContent(fileName: String?) -> FileShareService.ShareableContent {
        renderer.shareableContent(of: self, fileName: fileName)
    }

    // MARK: - iOS factory

    /// The view for the tool row's hosted surface, or nil when `existing` already
    /// displays this document (same source, and for tables the same theme), so the
    /// caller keeps it.
    @MainActor
    func makeInlineView(itemID: String, reusing existing: UIView?) -> UIView? {
        renderer.makeInlineView(of: self, itemID: itemID, reusing: existing)
    }

    /// The rendered body the full-screen reader installs.
    @MainActor
    func makeFullScreenBody(
        palette: ThemePalette,
        readerPreferences: FullScreenReaderPreferences
    ) -> any ReaderBody {
        renderer.makeFullScreenBody(of: self, palette: palette, readerPreferences: readerPreferences)
    }
}

/// A family whose text renders natively in the tool row, the full-screen
/// reader and export: a table or a map. Like every `ContentRenderer`, its
/// hooks are static and take the document they render.
protocol NativeDocumentRenderer: ContentRenderer {
    static var kindName: String { get }
    /// Smallest height the hosted view may measure to inside the tool row's
    /// capped viewport.
    static var minInlineViewportHeight: CGFloat { get }
    /// Reader-preference family; nil when the rendered view ignores preferences.
    static var readerFamily: FullScreenReaderContentFamily? { get }
    /// Largest UTF-8 text size this family opens rendered before falling back to plain text.
    static var formattedTextByteLimit: Int { get }
    static func sourceToggleTitle(of document: DocumentFamily, showingSource: Bool) -> String?
    /// Whether it draws `format`, a row of its family, natively: whether an
    /// adapter reads the format as the family's model (`FormatAdapters`).
    static func renders(_ format: FormatID) -> Bool
    /// Whether `format` is binary (cannot be initialized from text or shown as Source).
    static func isBinary(_ format: FormatID) -> Bool

    /// Content the reader shows when the user toggles to Source; nil for binary formats.
    static func sourceContent(of document: DocumentFamily) -> FullScreenCodeContent?
    static func shareableContent(of document: DocumentFamily, fileName: String?) -> FileShareService.ShareableContent
    /// The tool row's hosted view, or nil when `existing` already displays this
    /// document. The parse plan is resolved once for both the check and the
    /// new view.
    @MainActor static func makeInlineView(of document: DocumentFamily, itemID: String, reusing existing: UIView?) -> UIView?
    @MainActor static func makeFullScreenBody(
        of document: DocumentFamily,
        palette: ThemePalette,
        readerPreferences: FullScreenReaderPreferences
    ) -> any ReaderBody
}

/// A file of a format the renderer draws renders as its document everywhere;
/// any other text of its family shows as plain text.
extension NativeDocumentRenderer {
    static var formattedTextByteLimit: Int { FullScreenCodeContent.formattedTextByteLimit }
    static func isBinary(_ format: FormatID) -> Bool { false }

    static func readerContent(
        text: String,
        filePath: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FullScreenCodeContent {
        guard let document = DocumentFamily(text: text, filePath: filePath, format: format) else {
            return .plainText(content: text, filePath: filePath)
        }
        return .document(document)
    }

    static func shareableContent(
        text: String,
        filePath: String?,
        fileName: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FileShareService.ShareableContent {
        guard let document = DocumentFamily(text: text, filePath: filePath, format: format) else {
            return .plainText(text, fileName: fileName)
        }
        return shareableContent(of: document, fileName: fileName)
    }

    static func toolContent(
        _ file: ToolContentDescriptor.File,
        format: ContentFormat
    ) -> ToolPresentationBuilder.ToolExpandedContent {
        guard let document = DocumentFamily(text: file.text, filePath: file.filePath, format: format) else {
            return .code(text: file.text, language: file.language, startLine: file.startLine ?? 1, filePath: file.filePath)
        }
        return .document(document)
    }
}

/// A table format, drawn as a grid of the rows its adapter reads.
enum TableContentRenderer: NativeDocumentRenderer {
    static let kindName = "delimitedTable"
    static let minInlineViewportHeight: CGFloat = 1
    static let readerFamily: FullScreenReaderContentFamily? = .table
    static let formattedTextByteLimit = FullScreenCodeContent.tableTextByteLimit

    static func sourceToggleTitle(of document: DocumentFamily, showingSource: Bool) -> String? {
        showingSource ? String(localized: "Table") : String(localized: "Source")
    }

    static func renders(_ format: FormatID) -> Bool {
        FormatAdapters.table(for: format) != nil
    }

    static func sourceContent(of document: DocumentFamily) -> FullScreenCodeContent? {
        .plainText(content: document.text, filePath: document.filePath)
    }

    static func shareableContent(of document: DocumentFamily, fileName: String?) -> FileShareService.ShareableContent {
        .plainText(document.text, fileName: fileName)
    }

    @MainActor
    static func makeInlineView(of document: DocumentFamily, itemID: String, reusing existing: UIView?) -> UIView? {
        let plan = plan(of: document)
        if let table = existing as? DelimitedTableRenderView, table.displays(plan) {
            return nil
        }
        let view = DelimitedTableRenderView(plan: plan)
        view.accessibilityIdentifier = "chat.timeline.row.\(itemID).delimitedTable"
        return view
    }

    @MainActor
    static func makeFullScreenBody(
        of document: DocumentFamily,
        palette: ThemePalette,
        readerPreferences: FullScreenReaderPreferences
    ) -> any ReaderBody {
        let view = DelimitedTableRenderView(
            source: document.text,
            format: document.format,
            palette: palette,
            configuration: .fullScreen
        )
        view.applyReaderPreferences(readerPreferences)
        view.accessibilityIdentifier = "full-screen.delimited-table.body"
        return view
    }

    private static func plan(of document: DocumentFamily) -> DelimitedTableViewerPlan {
        DelimitedTableViewerPlan.parsing(document.text, as: document.format)
    }
}

/// A geo format, drawn as a map of the GeoJSON its adapter reads.
///
/// Text geo formats (GeoJSON, TopoJSON, GPX, KML, TCX) open in the reader from
/// their UTF-8 text; binary geo formats (FIT) open through `GeoFileRenderer`.
enum GeoContentRenderer: NativeDocumentRenderer {
    static let kindName = "geoJSON"
    static let minInlineViewportHeight: CGFloat = 180
    static let readerFamily: FullScreenReaderContentFamily? = nil

    static func fileRenderer(for format: ContentFormat) -> (any FileRenderer.Type)? {
        guard let id = format.id, isBinary(id) else { return nil }
        return GeoFileRenderer.self
    }

    static func isBinary(_ format: FormatID) -> Bool {
        FormatAdapters.geo(for: format)?.isBinary == true
    }

    static func sourceToggleTitle(of document: DocumentFamily, showingSource: Bool) -> String? {
        guard !document.isBinary else { return nil }
        return showingSource ? String(localized: "Rendered") : String(localized: "Source")
    }

    static func renders(_ format: FormatID) -> Bool {
        FormatAdapters.geo(for: format) != nil
    }

    /// The source as its format's language: JSON for GeoJSON/TopoJSON, XML for
    /// GPX/KML/TCX, and nil for binary formats like FIT.
    static func sourceContent(of document: DocumentFamily) -> FullScreenCodeContent? {
        guard !document.isBinary else { return nil }
        switch sourceLanguage(of: document) {
        case .json: return .code(content: document.text, language: "json", filePath: document.filePath, startLine: 1)
        case let language: return .code(content: document.text, language: language?.displayName, filePath: document.filePath, startLine: 1)
        }
    }

    static func shareableContent(of document: DocumentFamily, fileName: String?) -> FileShareService.ShareableContent {
        if let rawData = document.rawData {
            let name = fileName.map { ($0 as NSString).lastPathComponent } ?? "activity.\(document.format.rawValue)"
            return .fileData(rawData, filename: name)
        }
        switch sourceLanguage(of: document) {
        case .json: return .json(document.text, fileName: fileName)
        case let language: return .code(document.text, language: language?.displayName, fileName: fileName)
        }
    }

    private static func sourceLanguage(of document: DocumentFamily) -> SyntaxLanguage? {
        FileKindTable.row(for: document.format).kind.syntaxLanguage
    }

    @MainActor
    static func makeInlineView(of document: DocumentFamily, itemID: String, reusing existing: UIView?) -> UIView? {
        let plan = plan(of: document)
        if let map = existing as? GeoJSONMapView, map.displays(plan) {
            return nil
        }
        let view = GeoJSONMapView(plan: plan, showsActivitySummary: true)
        view.accessibilityIdentifier = "chat.timeline.row.\(itemID).geojson"
        return view
    }

    @MainActor
    static func makeFullScreenBody(
        of document: DocumentFamily,
        palette: ThemePalette,
        readerPreferences: FullScreenReaderPreferences
    ) -> any ReaderBody {
        let plan = plan(of: document)
        // A recorded activity opens with its stats, charts, laps and splits.
        if let activity = plan.geoJSONData.flatMap(GeoActivity.read) {
            let view = GeoActivityDetailView(plan: plan, activity: activity, palette: palette)
            view.accessibilityIdentifier = "fullScreen.activity.body"
            return view
        }
        let view = GeoJSONMapView(plan: plan)
        view.applyReaderPreferences(readerPreferences)
        view.accessibilityIdentifier = "full-screen.geojson.body"
        return view
    }

    private static func plan(of document: DocumentFamily) -> GeoJSONViewerPlan {
        if let rawData = document.rawData {
            return GeoJSONViewerPlan.parsing(data: rawData, as: document.format)
        }
        return GeoJSONViewerPlan.parsing(document.text, as: document.format)
    }
}
