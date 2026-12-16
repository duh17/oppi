import Foundation

/// Reads one format's source text or bytes as the model its family's renderer
/// draws: the step between a `protocol/formats.json` row and the renderer of
/// its family. Pure: same input yields the same model (a map's GeoJSON bytes
/// too, so write JSON with `.sortedKeys`): a view keeps itself when it already
/// shows the model (`displays(_:)`).
///
/// A family's renderer draws a format when an adapter of that family exists
/// for its id (`FormatAdapters`), so a new format of an existing family is its
/// row, its adapter in `FormatAdapters.all` and its fixture
/// (`protocol/fixtures/formats/<id>/`).
protocol FormatAdapter: Sendable {
    static var format: FormatID { get }
}

/// A geo format read as the GeoJSON `MKGeoJSONDecoder` decodes.
///
/// Text formats (GeoJSON, TopoJSON, GPX, KML, TCX) implement `adapt(_ text:)`
/// and inherit UTF-8 decoding in `adapt(_ data:)`. Binary formats (FIT) set
/// `isBinary = true` and implement `adapt(_ data:)` directly.
protocol GeoFormatAdapter: FormatAdapter {
    static var isBinary: Bool { get }
    static func adapt(_ data: Data) throws(FormatAdapterFailure) -> Data
    static func adapt(_ text: String) throws(FormatAdapterFailure) -> Data
}

extension GeoFormatAdapter {
    static var isBinary: Bool { false }

    static func adapt(_ data: Data) throws(FormatAdapterFailure) -> Data {
        try adapt(String(decoding: data, as: UTF8.self))
    }
}

/// A table format read as the grid's rows, bounded for inline previews or
/// row-indexed over UTF-8 bytes for large full-screen tables.
protocol TableFormatAdapter: FormatAdapter {
    static var separator: Character { get }
    static func adapt(_ text: String) -> DelimitedTable
    static func adapt(_ text: String, limits: DelimitedTable.Limits) -> DelimitedTable
    static func adaptIndexed(_ text: String, limits: DelimitedTable.Limits) -> IndexedDelimitedTable
    static func adaptIndexedIfNotCancelled(
        _ text: String,
        limits: DelimitedTable.Limits,
        isCancelled: () -> Bool
    ) -> IndexedDelimitedTable?
}

extension TableFormatAdapter {
    static func adapt(_ text: String) -> DelimitedTable {
        adapt(text, limits: .display)
    }

    static func adapt(_ text: String, limits: DelimitedTable.Limits) -> DelimitedTable {
        DelimitedTable.parse(text, separator: separator, limits: limits)
    }

    static func adaptIndexed(_ text: String, limits: DelimitedTable.Limits) -> IndexedDelimitedTable {
        IndexedDelimitedTable.parse(text, separator: separator, limits: limits)
    }

    static func adaptIndexedIfNotCancelled(
        _ text: String,
        limits: DelimitedTable.Limits,
        isCancelled: () -> Bool
    ) -> IndexedDelimitedTable? {
        IndexedDelimitedTable.parseIfNotCancelled(text, separator: separator, limits: limits, isCancelled: isCancelled)
    }
}

/// Why source text or bytes do not read as their format: the reason the renderer shows.
struct FormatAdapterFailure: Error, LocalizedError, Equatable, Sendable {
    let reason: String

    var errorDescription: String? { reason }
}

/// The adapters, one per format, and the lookups the renderers ask.
enum FormatAdapters {
    static let all: [any FormatAdapter.Type] = [
        CSVAdapter.self,
        TSVAdapter.self,
        GeoJSONAdapter.self,
        TopoJSONAdapter.self,
        GPXAdapter.self,
        KMLAdapter.self,
        TCXAdapter.self,
        FITAdapter.self,
    ]

    private static let byFormat = Dictionary(uniqueKeysWithValues: all.map { ($0.format, $0) })

    /// The adapter that reads `format` for the map; nil when no map reads it.
    static func geo(for format: FormatID) -> (any GeoFormatAdapter.Type)? {
        byFormat[format] as? any GeoFormatAdapter.Type
    }

    /// The adapter that reads `format` for the grid; nil when no grid reads it.
    static func table(for format: FormatID) -> (any TableFormatAdapter.Type)? {
        byFormat[format] as? any TableFormatAdapter.Type
    }
}

enum CSVAdapter: TableFormatAdapter {
    static let format = FormatID.csv
    static let separator: Character = ","
}

enum TSVAdapter: TableFormatAdapter {
    static let format = FormatID.tsv
    static let separator: Character = "\t"
}

/// GeoJSON is the map's own model: its bytes as they are, once they parse.
enum GeoJSONAdapter: GeoFormatAdapter {
    static let format = FormatID.geojson

    static func adapt(_ text: String) throws(FormatAdapterFailure) -> Data {
        guard let data = text.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: data)) != nil else {
            throw FormatAdapterFailure(reason: "Invalid JSON")
        }
        return data
    }
}
