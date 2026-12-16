import Foundation

/// The one table of file extensions the app knows: which kind each opens as,
/// the MIME type the media players and image decoders are told, and whether
/// the viewer paints it by loading its text into a web view.
///
/// The rows are generated from `protocol/formats.json`, which the server's
/// file serving reads too (`FormatTable.generated.swift`, written by
/// `clients/apple/scripts/generate-format-table.ts`). Extensions not listed
/// are source code (`SyntaxLanguage.detect`) or plain text. `FileKind.detect`
/// is the entry point for a path; the lookups below serve callers that hold
/// only an extension.
enum FileKindTable {
    struct Row: Sendable {
        let id: FormatID
        let extensions: [String]
        let kind: FileKind
        let family: FormatFamily
        /// What a player or decoder is told when it has only the extension
        /// (`appMime`). Rows the app opens as text may carry one for players
        /// (AIFF); Reality files carry one because they are not
        /// `public.3d-content`, so Share names them by it.
        let mimeType: String?
        /// The viewer loads the file's text into a web view (HTML and SVG).
        let rendersAsWebString: Bool
        /// Whether a document embeds and links files of this format in place
        /// (`MarkdownDataKind`). Binary linked formats (FIT) set this without
        /// `fences`.
        let isLinked: Bool
        /// A linked row's fence languages: a document draws a block under one
        /// in place (`MarkdownDataKind`). Empty for every other row.
        let fences: [String]

        init(
            _ id: FormatID,
            _ extensions: [String],
            _ kind: FileKind,
            family: FormatFamily,
            mimeType: String? = nil,
            rendersAsWebString: Bool = false,
            isLinked: Bool = false,
            fences: [String] = []
        ) {
            self.id = id
            self.extensions = extensions
            self.kind = kind
            self.family = family
            self.mimeType = mimeType
            self.rendersAsWebString = rendersAsWebString
            self.isLinked = isLinked
            self.fences = fences
        }
    }

    private static let rowsByID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })

    /// The row of a format id: every id is a row's (both are generated from
    /// the rows with an `appKind`).
    static func row(for id: FormatID) -> Row {
        guard let row = rowsByID[id] else { preconditionFailure("\(id) has no row") }
        return row
    }

    private static let rowsByFence: [String: Row] = {
        var table: [String: Row] = [:]
        for row in rows {
            for fence in row.fences where table[fence] == nil {
                table[fence] = row
            }
        }
        return table
    }()

    /// The linked row for a fence language as `MarkdownFence.language` reads it.
    static func row(forFence language: String) -> Row? {
        rowsByFence[language]
    }

    private static let rowsByExtension: [String: Row] = {
        var table: [String: Row] = [:]
        for row in rows {
            for ext in row.extensions where table[ext] == nil {
                table[ext] = row
            }
        }
        return table
    }()

    /// The row for a lowercased extension without its dot.
    static func row(forExtension ext: String) -> Row? {
        rowsByExtension[ext]
    }

    /// The MIME type for an extension, in any case, with or without the player's
    /// category: `image/`, `audio/`, or `video/`.
    static func mimeType(forExtension ext: String?, prefix: String) -> String? {
        guard let mime = rowsByExtension[(ext ?? "").lowercased()]?.mimeType, mime.hasPrefix(prefix) else {
            return nil
        }
        return mime
    }

    /// Whether the viewer paints this path by loading its text into a web view.
    static func rendersAsWebString(path: String) -> Bool {
        rowsByExtension[(path as NSString).pathExtension.lowercased()]?.rendersAsWebString ?? false
    }
}

/// A file's format as the renderers and a document's embeds see it: what
/// `FileKind.detect` makes of it, the `protocol/formats.json` row that names
/// it, and the family that renders it (`RendererRegistry` in the app).
struct ContentFormat: Sendable {
    let kind: FileKind
    /// The extension's row, or for a `.json` file the row its content sniffs
    /// as (GeoJSON, TopoJSON). Nil for source code, JSON and plain text.
    let row: FileKindTable.Row?

    init(path: String?, content: String? = nil) {
        self.init(kind: FileKind.detect(from: path, content: content), path: path)
    }

    /// The format of a row the caller already holds, as a map block holds its
    /// linked row.
    init(row: FileKindTable.Row) {
        kind = row.kind
        self.row = row
    }

    /// The format of a file whose kind is already detected (`FileKind.detect`
    /// for `path`, or a sniff of content that has no path, as a tool's read).
    init(kind: FileKind, path: String?) {
        let ext = ((path ?? "") as NSString).pathExtension.lowercased()
        self.kind = kind
        row = FileKindTable.row(forExtension: ext)
            ?? FileKindTable.rows.first { $0.family == .geo && $0.kind == kind }
    }

    var id: FormatID? { row?.id }

    /// What renders it. A row the app opens as plain text (AIFF and Ogg
    /// audio, which it names only for players) renders as text.
    var family: FormatFamily {
        guard let row, row.kind != .plain else { return .text }
        return row.family
    }
}
