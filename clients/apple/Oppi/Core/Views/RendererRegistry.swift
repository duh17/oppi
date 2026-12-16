import Foundation

/// A file's format as the renderers see it: what `FileKind.detect` makes of
/// it, the `protocol/formats.json` row that names it, and the family that
/// renders it.
struct ContentFormat: Sendable {
    let kind: FileKind
    /// The extension's row, or for a `.json` file the row its content sniffs
    /// as (GeoJSON, TopoJSON). Nil for source code, JSON and plain text.
    let row: FileKindTable.Row?

    init(path: String?, content: String? = nil) {
        let kind = FileKind.detect(from: path, content: content)
        let ext = ((path ?? "") as NSString).pathExtension.lowercased()
        self.kind = kind
        row = FileKindTable.row(forExtension: ext).flatMap { $0.kind == kind ? $0 : nil }
            ?? FileKindTable.rows.first { $0.family == .geo && $0.kind == kind }
    }

    var id: FormatID? { row?.id }

    /// The `RendererRegistry` key. A row the app opens as plain text (AIFF
    /// and Ogg audio, which it names only for players) renders as text.
    var family: FormatFamily {
        guard let row, row.kind != .plain else { return .text }
        return row.family
    }
}

/// How one `FormatFamily` renders. Each family has one conformance, and
/// `RendererRegistry` is the only place that maps a family to it; a
/// conformance tells its family's formats apart by `ContentFormat.id`.
///
/// Today's surfaces: the file viewer reads a file through the
/// `FileRenderer` its family names, or shows its text in the reader as
/// `readerContent`. Tables and maps also render in tool rows and export
/// through `NativeDocumentRenderer`.
protocol ContentRenderer {
    /// The renderer the file viewer reads a file of `format` with; nil when
    /// the viewer reads it as text and shows `readerContent`.
    static func fileRenderer(for format: ContentFormat) -> (any FileRenderer.Type)?
    /// What the reader shows for `text` read from a file of `format`.
    /// `resourceAccess` is where a document's links, images, media and chart
    /// data are read.
    static func readerContent(
        text: String,
        filePath: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FullScreenCodeContent
}

extension ContentRenderer {
    static func fileRenderer(for format: ContentFormat) -> (any FileRenderer.Type)? { nil }

    /// Text of a format the app does not read as text shows as plain text.
    static func readerContent(
        text: String,
        filePath: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FullScreenCodeContent {
        .plainText(content: text, filePath: filePath)
    }
}

/// The one map from a family to its renderer. A new family is a compile
/// error here until it has one.
enum RendererRegistry {
    static func renderer(for family: FormatFamily) -> any ContentRenderer.Type {
        switch family {
        case .document: DocumentContentRenderer.self
        case .diagram: DiagramContentRenderer.self
        case .html: HTMLContentRenderer.self
        case .table: TableContentRenderer.self
        case .geo: GeoContentRenderer.self
        case .image: ImageContentRenderer.self
        case .audio: AudioContentRenderer.self
        case .video: VideoContentRenderer.self
        case .model3d: Model3DContentRenderer.self
        case .text: TextContentRenderer.self
        case .binary: BinaryContentRenderer.self
        }
    }
}

/// Source code, structured data and plain text: highlighted where the kind
/// names a language.
enum TextContentRenderer: ContentRenderer {
    static func readerContent(
        text: String,
        filePath: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FullScreenCodeContent {
        if format.kind == .json {
            return .code(content: text, language: "json", filePath: filePath, startLine: 1)
        }
        if let language = format.kind.codeLanguage {
            return .code(content: text, language: language.displayName, filePath: filePath, startLine: 1)
        }
        return .plainText(content: text, filePath: filePath)
    }
}

/// Markdown, Org and LaTeX in the reader; PDF and EPUB through their own
/// file renderers.
enum DocumentContentRenderer: ContentRenderer {
    static func fileRenderer(for format: ContentFormat) -> (any FileRenderer.Type)? {
        switch format.id {
        case .pdf: PDFFileRenderer.self
        case .epub: BookFileRenderer.self
        default: nil
        }
    }

    static func readerContent(
        text: String,
        filePath: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FullScreenCodeContent {
        switch format.id {
        case .markdown, .mdx:
            .markdown(content: text, filePath: filePath, resourceAccess: resourceAccess)
        case .org:
            .orgMode(content: text, filePath: filePath, resourceAccess: resourceAccess)
        case .latex:
            .latex(content: text, filePath: filePath)
        default:
            .plainText(content: text, filePath: filePath)
        }
    }
}

/// Mermaid and Graphviz sources.
enum DiagramContentRenderer: ContentRenderer {
    static func readerContent(
        text: String,
        filePath: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FullScreenCodeContent {
        switch format.id {
        case .mermaid: .mermaid(content: text, filePath: filePath)
        case .graphviz: .graphviz(content: text, filePath: filePath)
        default: .plainText(content: text, filePath: filePath)
        }
    }
}

enum HTMLContentRenderer: ContentRenderer {
    static func readerContent(
        text: String,
        filePath: String?,
        format: ContentFormat,
        resourceAccess: MarkdownResourceAccess
    ) -> FullScreenCodeContent {
        .html(content: text, filePath: filePath)
    }
}

enum ImageContentRenderer: ContentRenderer {
    static func fileRenderer(for format: ContentFormat) -> (any FileRenderer.Type)? { ImageFileRenderer.self }
}

enum AudioContentRenderer: ContentRenderer {
    static func fileRenderer(for format: ContentFormat) -> (any FileRenderer.Type)? { AudioFileRenderer.self }
}

enum VideoContentRenderer: ContentRenderer {
    static func fileRenderer(for format: ContentFormat) -> (any FileRenderer.Type)? { VideoFileRenderer.self }
}

enum Model3DContentRenderer: ContentRenderer {
    static func fileRenderer(for format: ContentFormat) -> (any FileRenderer.Type)? { USDZFileRenderer.self }
}

enum BinaryContentRenderer: ContentRenderer {
    static func fileRenderer(for format: ContentFormat) -> (any FileRenderer.Type)? { BinaryFileRenderer.self }
}
