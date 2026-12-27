import UIKit

/// An image file: the zoomable viewer itself, under the file viewer's bar.
final class ImageFileRenderer: FileRenderer {
    /// What the viewer shows of the bytes.
    private enum Picture: Sendable {
        case still(UIImage)
        /// SVG and moving pictures, which the web view draws from the bytes.
        case drawn(mimeType: String?)
        case none
    }

    private let data: Data
    private let picture: Picture
    private let file: FileRenderInput
    private weak var still: FullScreenImageViewController?

    private init(data: Data, picture: Picture, file: FileRenderInput) {
        self.data = data
        self.picture = picture
        self.file = file
    }

    static func load(_ file: FileRenderInput) async throws -> ImageFileRenderer? {
        guard let data = try await file.bytes()?.data else { return nil }
        let mimeType = MediaMimeType.imageMimeType(forPathExtension: file.fileExtension)
        let picture = await Task.detached(priority: .userInitiated) { Self.picture(data, mimeType: mimeType) }.value
        guard file.isCurrent() else { return nil }
        return ImageFileRenderer(data: data, picture: picture, file: file)
    }

    /// The most pixels a still is decoded to, a little more than a phone's largest photo, and its longest side, which
    /// is the largest texture a layer draws.
    nonisolated private static let mostPixels: CGFloat = 50_000_000
    nonisolated private static let longestSide: CGFloat = 16_384

    nonisolated private static func picture(_ data: Data, mimeType: String?) -> Picture {
        let info = ImageMediaInspector.inspect(data: data, mimeType: mimeType)
        if info.isAnimated || info.prefersWebRenderer { return .drawn(mimeType: info.normalizedMimeType) }
        let size = info.pixelSize ?? .zero
        let (longest, pixels) = (max(size.width, size.height), size.width * size.height)
        let whole = longest <= longestSide && pixels <= mostPixels
        let image = whole
            ? UIImage(data: data)
            : ImageMediaInspector.downsampledImage(
                data: data, maxPixelSize: min(longestSide, longest * min(1, (mostPixels / pixels).squareRoot()))
            )
        if let image { return .still(image.preparingForDisplay() ?? image) }
        return MediaMimeType.isSupportedImageMimeType(info.normalizedMimeType) ? .drawn(mimeType: info.normalizedMimeType) : .none
    }

    /// Coming back from Annotate keeps the zoom.
    static var retention: FileRendererRetention { .keepOnReshow }

    func mount(in host: FileRendererHost) -> UIView {
        if host.showsPictureCard { return mountCard(in: host) }
        let destination = host.addToChatDestination
        let viewer: UIViewController
        switch picture {
        case .still(let image):
            let still = FullScreenImageViewController(
                image: image, presentationMode: .page,
                addToChatDestination: destination, originalImageData: data
            )
            self.still = still
            viewer = still
        case .drawn(let mimeType):
            viewer = FullScreenImageDataPreviewViewController(
                data: data, mimeType: mimeType, title: file.fileName, presentationMode: .page, addToChatDestination: destination
            )
        case .none:
            return host.unavailable(.failed(title: String(localized: "Image preview unavailable"), message: nil, retry: nil))
        }
        let page = UIView()
        host.addPage(page)
        return host.mountChild(viewer) {
            viewer.view.translatesAutoresizingMaskIntoConstraints = false
            page.addSubview(viewer.view)
            NSLayoutConstraint.activate([
                viewer.view.topAnchor.constraint(equalTo: page.topAnchor),
                viewer.view.bottomAnchor.constraint(equalTo: page.bottomAnchor),
                viewer.view.leadingAnchor.constraint(equalTo: page.leadingAnchor),
                viewer.view.trailingAnchor.constraint(equalTo: page.trailingAnchor),
            ])
            return page
        }
    }

    /// The picture on a card, which a tap opens full screen.
    private func mountCard(in host: FileRendererHost) -> UIView {
        let page = UIView()
        host.addPage(page)
        let scroll = UIScrollView()
        scroll.alwaysBounceVertical = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        page.addSubview(scroll)
        let safe = page.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: safe.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
        ])
        let image = DataImagePreviewView(
            data: data,
            mimeType: MediaMimeType.imageMimeType(forPathExtension: file.fileExtension),
            maxPixelSize: 2_400
        )
        image.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(image)
        let inset: CGFloat = 16
        NSLayoutConstraint.activate([
            image.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: inset),
            image.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -inset),
            image.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: inset),
            image.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -inset),
        ])
        return page
    }

    var share: ShareableFile { .loaded(.imageData(data, filename: file.fileName)) }
    var isPicture: Bool { if case .none = picture { false } else { true } }
    var menuActions: [UIMenuElement] { still.map { [$0.saveAction] } ?? [] }
}
