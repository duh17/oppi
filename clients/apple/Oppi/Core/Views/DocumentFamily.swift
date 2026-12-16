import UIKit

/// A file the app renders natively as a document instead of text or Markdown:
/// a CSV/TSV table or a GeoJSON/TopoJSON map. It carries the file's source text
/// and optional path, and answers every question the tool row, the full-screen
/// reader and export ask about those two kinds by asking its family's
/// `NativeDocumentRenderer`.
///
/// Callers hold a `DocumentFamily` (as `ToolExpandedContent.document` or
/// `FullScreenCodeContent.document`) and ask it for facts, views or export
/// content; none of them branches on the kind. The renderers
/// (`TableContentRenderer`, `GeoContentRenderer`) hold the per-kind answers;
/// `renderer` is the one switch that names them.
///
/// The rendered-fence path (Mermaid, maps, LaTeX in assistant Markdown) does not
/// go through this type: its segments load, measure and update through their own
/// per-fence lifecycles.
enum DocumentFamily: Equatable {
    case delimitedTable(text: String, filePath: String?)
    /// `kind` comes from whoever knows it (the file's `FileKind`, a fence's
    /// language), never from `filePath`: a fence or a source embed has none.
    case geoJSON(text: String, filePath: String?, kind: GeoJSONViewerPlan.Kind)

    /// The family that renders `fileKind`, or nil when it is not a document
    /// format.
    init?(fileKind: FileKind, text: String, filePath: String?) {
        switch fileKind {
        case .csv, .tsv:
            self = .delimitedTable(text: text, filePath: filePath)
        default:
            guard let kind = GeoJSONViewerPlan.Kind(fileKind: fileKind) else { return nil }
            self = .geoJSON(text: text, filePath: filePath, kind: kind)
        }
    }

    var text: String {
        switch self {
        case .delimitedTable(let text, _), .geoJSON(let text, _, _):
            return text
        }
    }

    var filePath: String? {
        switch self {
        case .delimitedTable(_, let filePath), .geoJSON(_, let filePath, _):
            return filePath
        }
    }

    /// This document's renderer, holding its text.
    private var renderer: any NativeDocumentRenderer {
        switch self {
        case .delimitedTable(let text, let filePath):
            TableContentRenderer(text: text, filePath: filePath)
        case .geoJSON(let text, let filePath, let kind):
            GeoContentRenderer(text: text, filePath: filePath, kind: kind)
        }
    }

    /// Stable label for change detection and perf telemetry.
    var kindName: String { type(of: renderer).kindName }

    // MARK: - Tool row traits

    /// What the expanded tool row needs to know about a hosted document. Every
    /// family scrolls itself inside the capped viewport, takes tap/pinch
    /// activation and opens full screen, so only the height floor varies.
    struct InlineTraits: Equatable {
        /// Smallest height the hosted view may measure to inside the capped viewport.
        let minViewportHeight: CGFloat
    }

    var inline: InlineTraits {
        InlineTraits(minViewportHeight: type(of: renderer).minInlineViewportHeight)
    }

    // MARK: - Full-screen reader traits

    /// Content the reader shows when the user toggles to Source.
    var sourceContent: FullScreenCodeContent { renderer.sourceContent }

    func sourceToggleTitle(showingSource: Bool) -> String {
        type(of: renderer).sourceToggleTitle(showingSource: showingSource)
    }

    /// Reader-preference family; nil when the rendered view ignores preferences.
    var readerFamily: FullScreenReaderContentFamily? { type(of: renderer).readerFamily }

    // MARK: - Export

    func shareableContent(fileName: String?) -> FileShareService.ShareableContent {
        renderer.shareableContent(fileName: fileName)
    }

    // MARK: - iOS factory

    /// The view for the tool row's hosted surface, or nil when `existing` already
    /// displays this document (same source, and for tables the same theme), so the
    /// caller keeps it.
    @MainActor
    func makeInlineView(itemID: String, reusing existing: UIView?) -> UIView? {
        renderer.makeInlineView(itemID: itemID, reusing: existing)
    }

    /// The rendered body the full-screen reader installs.
    @MainActor
    func makeFullScreenBody(
        palette: ThemePalette,
        readerPreferences: FullScreenReaderPreferences
    ) -> any ReaderBody {
        renderer.makeFullScreenBody(palette: palette, readerPreferences: readerPreferences)
    }
}

/// A family whose text renders natively in the tool row, the full-screen
/// reader and export: a table or a map. An instance holds one document's text.
protocol NativeDocumentRenderer: ContentRenderer {
    static var kindName: String { get }
    /// Smallest height the hosted view may measure to inside the tool row's
    /// capped viewport.
    static var minInlineViewportHeight: CGFloat { get }
    /// Reader-preference family; nil when the rendered view ignores preferences.
    static var readerFamily: FullScreenReaderContentFamily? { get }
    static func sourceToggleTitle(showingSource: Bool) -> String

    /// Content the reader shows when the user toggles to Source.
    var sourceContent: FullScreenCodeContent { get }
    func shareableContent(fileName: String?) -> FileShareService.ShareableContent
    /// The tool row's hosted view, or nil when `existing` already displays this
    /// document. The parse plan is resolved once for both the check and the
    /// new view.
    @MainActor func makeInlineView(itemID: String, reusing existing: UIView?) -> UIView?
    @MainActor func makeFullScreenBody(
        palette: ThemePalette,
        readerPreferences: FullScreenReaderPreferences
    ) -> any ReaderBody
}

/// CSV and TSV, drawn as a table.
struct TableContentRenderer: NativeDocumentRenderer {
    let text: String
    let filePath: String?

    static func readerContent(
        text: String,
        filePath: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FullScreenCodeContent {
        .document(.delimitedTable(text: text, filePath: filePath))
    }

    static let kindName = "delimitedTable"
    static let minInlineViewportHeight: CGFloat = 1
    static let readerFamily: FullScreenReaderContentFamily? = .table

    static func sourceToggleTitle(showingSource: Bool) -> String {
        showingSource ? String(localized: "Table") : String(localized: "Source")
    }

    var sourceContent: FullScreenCodeContent {
        .plainText(content: text, filePath: filePath)
    }

    func shareableContent(fileName: String?) -> FileShareService.ShareableContent {
        .plainText(text, fileName: fileName)
    }

    @MainActor
    func makeInlineView(itemID: String, reusing existing: UIView?) -> UIView? {
        let plan = DelimitedTableViewerPlan.resolved(path: filePath, text: text)
        if let table = existing as? DelimitedTableRenderView, table.displays(plan) {
            return nil
        }
        let view = DelimitedTableRenderView(plan: plan)
        view.accessibilityIdentifier = "chat.timeline.row.\(itemID).delimitedTable"
        return view
    }

    @MainActor
    func makeFullScreenBody(
        palette: ThemePalette,
        readerPreferences: FullScreenReaderPreferences
    ) -> any ReaderBody {
        let view = DelimitedTableRenderView(
            plan: DelimitedTableViewerPlan.resolved(path: filePath, text: text),
            palette: palette
        )
        view.applyReaderPreferences(readerPreferences)
        view.allowsCellDetail = true
        view.bouncesVertically = true
        view.installFind()
        view.accessibilityIdentifier = "full-screen.delimited-table.body"
        return view
    }
}

/// GeoJSON and TopoJSON, drawn as a map.
struct GeoContentRenderer: NativeDocumentRenderer {
    let text: String
    let filePath: String?
    let kind: GeoJSONViewerPlan.Kind

    /// A map of the format's kind; text of a geo format this app cannot
    /// read as GeoJSON or TopoJSON shows as plain text.
    static func readerContent(
        text: String,
        filePath: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FullScreenCodeContent {
        guard let kind = GeoJSONViewerPlan.Kind(fileKind: format.kind) else {
            return .plainText(content: text, filePath: filePath)
        }
        return .document(.geoJSON(text: text, filePath: filePath, kind: kind))
    }

    static let kindName = "geoJSON"
    static let minInlineViewportHeight: CGFloat = 180
    static let readerFamily: FullScreenReaderContentFamily? = nil

    static func sourceToggleTitle(showingSource: Bool) -> String {
        showingSource ? String(localized: "Rendered") : String(localized: "Source")
    }

    var sourceContent: FullScreenCodeContent {
        .code(content: text, language: "json", filePath: filePath, startLine: 1)
    }

    func shareableContent(fileName: String?) -> FileShareService.ShareableContent {
        .json(text, fileName: fileName)
    }

    @MainActor
    func makeInlineView(itemID: String, reusing existing: UIView?) -> UIView? {
        let plan = GeoJSONViewerPlan.parsing(text, as: kind)
        if let map = existing as? GeoJSONMapView, map.displays(plan) {
            return nil
        }
        let view = GeoJSONMapView(plan: plan)
        view.accessibilityIdentifier = "chat.timeline.row.\(itemID).geojson"
        return view
    }

    @MainActor
    func makeFullScreenBody(
        palette: ThemePalette,
        readerPreferences: FullScreenReaderPreferences
    ) -> any ReaderBody {
        let view = GeoJSONMapView(plan: GeoJSONViewerPlan.parsing(text, as: kind))
        view.applyReaderPreferences(readerPreferences)
        view.accessibilityIdentifier = "full-screen.geojson.body"
        return view
    }
}
