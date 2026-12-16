import Testing
@testable import Oppi

/// The file viewer opens each format through the page its family's renderer
/// names (`RendererRegistry`).
@MainActor
@Suite("RendererRegistry")
struct RendererRegistryTests {
    /// Every row of the format table opens in the page its kind's preview
    /// category names: PDF and EPUB, both of the document family, open their
    /// own pages, and a row the app opens as plain text (AIFF) is read as text,
    /// not played, though its family is audio.
    @Test func everyFormatOpensInThePageItsKindNames() {
        for row in FileKindTable.rows {
            let path = "file.\(row.extensions[0])"
            let format = ContentFormat(path: path)
            let page = RendererRegistry.renderer(for: format.family).fileRenderer(for: format)
            let expected: (any FileRenderer.Type)? = switch row.kind.previewCategory {
            case .image: ImageFileRenderer.self
            case .audio: AudioFileRenderer.self
            case .video: VideoFileRenderer.self
            case .pdf: PDFFileRenderer.self
            case .model3D: USDZFileRenderer.self
            case .book: BookFileRenderer.self
            case .binary: BinaryFileRenderer.self
            case .text: nil
            }
            #expect(page.map { ObjectIdentifier($0) } == expected.map { ObjectIdentifier($0) }, "\(path)")
        }
    }
}
