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

        init(
            _ id: FormatID,
            _ extensions: [String],
            _ kind: FileKind,
            family: FormatFamily,
            mimeType: String? = nil,
            rendersAsWebString: Bool = false
        ) {
            self.id = id
            self.extensions = extensions
            self.kind = kind
            self.family = family
            self.mimeType = mimeType
            self.rendersAsWebString = rendersAsWebString
        }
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
