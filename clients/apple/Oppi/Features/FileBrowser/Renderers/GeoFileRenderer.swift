import UIKit

/// A binary geo activity file (such as Garmin FIT) in the file viewer: reads
/// its raw bytes, mounts the map reader with the activity stats card, and
/// shares the original binary file.
final class GeoFileRenderer: FileRenderer {
    private let document: DocumentFamily
    private let data: Data
    private let file: FileRenderInput

    private init(document: DocumentFamily, data: Data, file: FileRenderInput) {
        self.document = document
        self.data = data
        self.file = file
    }

    static func load(_ file: FileRenderInput) async throws -> GeoFileRenderer? {
        guard let read = try await file.bytes() else { return nil }
        let resolvedPath = read.resolvedHostPath
        let resolvedFormat = resolvedPath.map { ContentFormat(path: $0) }
        let format: ContentFormat
        let displayPath: String
        if let resolvedPath, let resolvedFormat, resolvedFormat.family == .geo {
            format = resolvedFormat
            displayPath = resolvedPath
        } else {
            format = ContentFormat(path: file.path)
            displayPath = resolvedPath ?? file.path
        }
        guard let document = DocumentFamily(data: read.data, filePath: displayPath, format: format) else {
            throw FormatAdapterFailure(reason: "Unsupported geo format")
        }
        return GeoFileRenderer(document: document, data: read.data, file: file)
    }

    var share: ShareableFile { .loaded(.fileData(data, filename: file.fileName)) }

    /// The mounted reader handles the back swipe itself.
    var ownsBackSwipe: Bool { true }

    func mount(in host: FileRendererHost) -> UIView {
        host.mountReader(.document(document))
    }
}
