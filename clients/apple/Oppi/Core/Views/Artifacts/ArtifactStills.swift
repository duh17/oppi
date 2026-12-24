import UIKit
import UniformTypeIdentifiers

/// Stills of what takes a web view, RealityKit or PDFKit, made off screen and ended after: a page, a
/// drawing, a 3D model, a PDF's first page.
///
/// One at a time, never while a list scrolls (most need the main thread), and each step only for
/// `limit`: one that takes longer throws. Nil says that there is nothing to see in the file.
@MainActor
enum ArtifactStills {
    static let limit: Duration = .seconds(5)

    /// The width a page is laid out at, a phone's: its top fills the still.
    private static let pageWidth: CGFloat = 390

    // MARK: Kinds

    /// The top of an HTML page (`FileShareService.htmlStill`), `side` points wide. Its own scripts never
    /// run, so nobody has to have opened it; one that draws everything by script, or needs files beside
    /// it, has nothing to show here.
    static func page(_ source: String, name: String, side: CGFloat, theme: ThemeID) async throws -> UIImage? {
        try await alone {
            let image = try await FileShareService.htmlStill(
                source, fileName: name, viewport: CGSize(width: pageWidth, height: pageWidth), width: side,
                style: style(of: theme), deadline: limit
            )
            return image.flatMap(seen)
        }
    }

    /// An SVG in the web view its viewer draws it in, which runs no script and loads nothing.
    static func drawing(_ data: Data, side: CGFloat, theme: ThemeID) async throws -> UIImage? {
        guard MediaMimeType.isSVGData(data) else { return nil }
        let ratio = min(max(MediaMimeType.extractSVGViewBoxAspectRatio(data) ?? 1, 0.2), 5)
        let url = await dataURL(data)
        return try await alone {
            let view = AnimatedImageWebContainerView(frame: CGRect(
                x: 0, y: 0, width: min(side, side * ratio), height: min(side, side / ratio)
            ))
            view.overrideUserInterfaceStyle = style(of: theme)
            let (states, state) = AsyncStream.makeStream(of: Bool.self)
            view.onRenderStateChange = { [weak view] in state.yield(view?.isRenderReady == true) }
            view.onLoadFailure = { state.yield(false) }
            view.apply(dataURLString: url)
            let detach = FileShareService.attachForExport(view)
            defer { detach() }
            return try await inTime {
                for await isReady in states {
                    guard isReady else { return nil }
                    // WebKit tells that it has loaded a drawing a moment before it has painted it.
                    for wait in [0, 50, 100, 200, 400] {
                        try await Task.sleep(for: .milliseconds(wait))
                        if let image = seen(try await view.snapshotRenderedImage()) { return image }
                    }
                    return nil
                }
                return nil
            }
        }
    }

    /// A 3D model as its viewer opens it.
    static func model(_ data: Data, name: String, pixels: Int) async throws -> UIImage? {
        try await alone {
            // A file of its own: a viewer's of the same model is written and removed by itself.
            let file = try await USDZLocalFileStore.shared.store(
                key: "still|\(UUID().uuidString)", pathExtension: (name as NSString).pathExtension, data: data
            )
            defer { Task { await USDZLocalFileStore.shared.release(file) } }
            return try await inTime {
                // One the viewer can't open either has nothing to show.
                guard let model = try? await Model3DLoader.load(fileURL: file.url).entity else { return nil }
                return seen(UIImage(cgImage: try await USDZRealityCanvas.still(of: model, pixels: pixels)))
            }
        }
    }

    /// The PDF page being drawn. Nothing stops PDFKit, so one given up goes on in the background, and
    /// no other starts beside it.
    private static var pdfDrawing: Task<UIImage?, Never>?
    static var isDrawingPDF: Bool { pdfDrawing != nil }

    /// A PDF's first page. One that takes too long has nothing to show, and isn't tried again.
    static func pdfPage(_ data: Data, pixels: CGFloat) async throws -> UIImage? {
        // One whose view just left ends in a moment. Awaited before the turn, it holds up no other kind.
        if let pdfDrawing { _ = await FileShareService.withinDeadline(.seconds(1)) { await pdfDrawing.value } }
        return try await alone {
            guard !isDrawingPDF else { throw URLError(.resourceUnavailable) }
            let page = Task {
                defer { pdfDrawing = nil }
                return await firstPage(data, pixels: pixels)
            }
            pdfDrawing = page
            do {
                return try await inTime { await page.value }
            } catch URLError.timedOut {
                return nil
            }
        }
    }

    @concurrent
    nonisolated private static func firstPage(_ data: Data, pixels: CGFloat) async -> UIImage? {
        PinPreviewStore.firstPage(ofPDF: data, pixels: pixels)?.image
    }

    /// Whether a file by this name is a document only the system could draw: Word, RTF, an e-book. It
    /// keeps its sign, since what Quick Look fetches or passes on for one nobody opened can't be told.
    static func isOfficeDocument(_ name: String) -> Bool {
        UTType(filenameExtension: (name as NSString).pathExtension.lowercased()).map {
            $0.conforms(to: .rtf) || ($0.conforms(to: .compositeContent) && !$0.conforms(to: .pdf))
        } ?? false
    }

    // MARK: Turns

    /// The still the next one waits for.
    private static var last: Task<Void, Never>?

    /// Runs `draw` after the still before it, once nothing scrolls. One whose view is gone ends unmade.
    private static func alone(_ draw: @escaping @MainActor () async throws -> UIImage?) async throws -> UIImage? {
        let before = last
        let turn = Task { @MainActor in
            await before?.value
            try Task.checkCancellation()
            // The run loop leaves this mode while a finger or its throw moves a list.
            await withCheckedContinuation { continuation in
                RunLoop.main.perform(inModes: [.default]) { continuation.resume() }
            }
            try Task.checkCancellation()
            return try await draw()
        }
        last = Task { _ = await turn.result }
        return try await withTaskCancellationHandler { try await turn.value } onCancel: { turn.cancel() }
    }

    private static func inTime(_ draw: @escaping @MainActor () async throws -> UIImage?) async throws -> UIImage? {
        let drawn: Result<UIImage?, any Error>? = await FileShareService.withinDeadline(limit) {
            do { return .success(try await draw()) } catch { return .failure(error) }
        }
        try Task.checkCancellation()
        guard let drawn else { throw URLError(.timedOut) }
        return try drawn.get()
    }

    // MARK: Parts

    private static func style(of theme: ThemeID) -> UIUserInterfaceStyle {
        theme.preferredColorScheme == .light ? .light : .dark
    }

    @concurrent
    nonisolated private static func dataURL(_ data: Data) async -> String {
        "data:image/svg+xml;base64,\(data.base64EncodedString())"
    }

    /// `image`, or nil when it is one colour all over: nothing was drawn.
    private static func seen(_ image: UIImage) -> UIImage? {
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let isDrawn = pixels.withUnsafeMutableBytes { buffer in
            guard let picture = image.cgImage, let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(picture, in: CGRect(x: 0, y: 0, width: side, height: side))
            return buffer.indices.contains { abs(Int(buffer[$0]) - Int(buffer[$0 % 4])) > 2 }
        }
        return isDrawn ? image : nil
    }
}
