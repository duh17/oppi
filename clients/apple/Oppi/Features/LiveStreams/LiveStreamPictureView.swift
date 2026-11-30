import AVFoundation
import UIKit

/// A live stream's picture: an `AVSampleBufferDisplayLayer` that decodes in hardware, aspect-fit
/// and letterboxed in black. Zoomable, it takes pinch zoom, pan, and a double tap between fit and
/// 2× on a `UIScrollView`, so zoom never fights the navigation pop gesture; the Markdown embed
/// leaves zoom off so its row scrolls with the chat.
@MainActor
final class LiveStreamPictureView: UIView, UIScrollViewDelegate {
    /// The renderer failed a frame and needs a flush before it decodes again.
    var onDecodeFailed: (() -> Void)?
    var zoomEnabled = false {
        didSet {
            scrollView.isUserInteractionEnabled = zoomEnabled
            if !zoomEnabled, scrollView.zoomScale != 1 { scrollView.setZoomScale(1, animated: false) }
        }
    }

    private let scrollView = UIScrollView()
    private let videoView = SampleLayerView()
    private var videoSize: CGSize = .zero
    private var lastBounds: CGSize = .zero
    private var decodeFailure: NSObjectProtocol?
    /// The renderer shows a `showCard` still, which the next frame flushes.
    private(set) var showsCard = false

    /// The layer Picture in Picture shows (`LiveStreamPictureInPicture`).
    var displayLayer: AVSampleBufferDisplayLayer? { videoView.sampleLayer }

    /// The renderer that a stream with sound runs on its clock (`LiveStreamPlayout`).
    var videoRenderer: AVSampleBufferVideoRenderer? { videoView.sampleLayer?.sampleBufferRenderer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 8
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.isUserInteractionEnabled = false
        addSubview(scrollView)
        scrollView.addSubview(videoView)
        videoView.sampleLayer?.videoGravity = .resizeAspect
        videoView.sampleLayer?.backgroundColor = UIColor.black.cgColor
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(toggleZoom))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)
        // Posted on a decoding thread: block observers on the main queue (dev/architecture-client.md).
        decodeFailure = NotificationCenter.default.addObserver(
            forName: AVSampleBufferVideoRenderer.didFailToDecodeNotification,
            object: videoView.sampleLayer?.sampleBufferRenderer,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onDecodeFailed?() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    isolated deinit {
        if let decodeFailure { NotificationCenter.default.removeObserver(decodeFailure) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scrollView.frame = bounds
        if bounds.size != lastBounds {
            lastBounds = bounds.size
            layoutPicture(resetZoom: true)
        }
    }

    /// Shows `sample` as soon as it decodes, or at its time on the stream's clock when the
    /// renderer runs on one. False when the renderer has failed and needs `clear()` and a
    /// keyframe before it decodes again.
    @discardableResult
    func enqueue(_ sample: CMSampleBuffer) -> Bool {
        if let format = CMSampleBufferGetFormatDescription(sample) {
            let dimensions = CMVideoFormatDescriptionGetPresentationDimensions(
                format, usePixelAspectRatio: true, useCleanAperture: true
            )
            if dimensions != videoSize, dimensions.width > 0, dimensions.height > 0 {
                videoSize = dimensions
                layoutPicture(resetZoom: false)
            }
        }
        guard let renderer = videoView.sampleLayer?.sampleBufferRenderer else { return false }
        if showsCard {
            // The card stays up until this frame decodes; a stream after a card starts at a
            // keyframe, because the states that show one reset the decoder.
            showsCard = false
            renderer.flush(removingDisplayedImage: false, completionHandler: nil)
        }
        guard renderer.status != .failed, !renderer.requiresFlushToResumeDecoding else { return false }
        renderer.enqueue(sample)
        return renderer.status != .failed
    }

    /// Flushes the renderer and removes the picture: off screen, in the background, or before
    /// a new chain starts at a keyframe.
    func clear() {
        showsCard = false
        videoView.sampleLayer?.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    /// Shows `title` and `detail` as a still picture, white on black and shaped like `shape`
    /// (16:9 without one): what Picture in Picture says in place of the stream, because its
    /// window shows only the pictures this layer gets. The stream's next frame replaces it.
    func showCard(title: String, detail: String?, shape: CGSize?) {
        guard let renderer = videoView.sampleLayer?.sampleBufferRenderer,
              let sample = Self.cardSample(title: title, detail: detail, shape: shape) else { return }
        renderer.flush(removingDisplayedImage: true, completionHandler: nil)
        renderer.enqueue(sample)
        showsCard = true
    }

    /// The card as one BGRA sample to show at once, its longer side 960 pixels.
    private static func cardSample(title: String, detail: String?, shape: CGSize?) -> CMSampleBuffer? {
        let aspect = shape.flatMap { $0.width > 0 && $0.height > 0 ? $0.width / $0.height : nil } ?? 16.0 / 9.0
        let width = Int(aspect >= 1 ? 960 : (960 * aspect).rounded())
        let height = Int(aspect >= 1 ? (960 / aspect).rounded() : 960)
        guard width > 0, height > 0 else { return nil }
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer
        ) == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.setFillColor(UIColor.black.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // UIKit draws top-down.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }
        let unit = CGFloat(min(width, height))
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let titleText = NSAttributedString(string: title, attributes: [
            .font: UIFont.systemFont(ofSize: unit * 0.1, weight: .semibold),
            .foregroundColor: UIColor.white,
            .paragraphStyle: paragraph,
        ])
        let detailText = detail.map {
            NSAttributedString(string: $0, attributes: [
                .font: UIFont.systemFont(ofSize: unit * 0.06),
                .foregroundColor: UIColor.white.withAlphaComponent(0.7),
                .paragraphStyle: paragraph,
            ])
        }
        let textWidth = CGFloat(width) * 0.84
        let bound = CGSize(width: textWidth, height: .greatestFiniteMagnitude)
        let titleHeight = ceil(titleText.boundingRect(with: bound, options: .usesLineFragmentOrigin, context: nil).height)
        let detailHeight = detailText.map { ceil($0.boundingRect(with: bound, options: .usesLineFragmentOrigin, context: nil).height) } ?? 0
        let gap = detailText == nil ? 0 : unit * 0.04
        var y = (CGFloat(height) - titleHeight - gap - detailHeight) / 2
        let x = (CGFloat(width) - textWidth) / 2
        titleText.draw(with: CGRect(x: x, y: y, width: textWidth, height: titleHeight), options: .usesLineFragmentOrigin, context: nil)
        y += titleHeight + gap
        detailText?.draw(with: CGRect(x: x, y: y, width: textWidth, height: detailHeight), options: .usesLineFragmentOrigin, context: nil)

        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &format
        ) == noErr, let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &sample
        ) == noErr, let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dictionary,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sample
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { videoView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerPicture()
    }

    /// The picture fits the view; a zoomed picture keeps its scale when the stream's size changes.
    private func layoutPicture(resetZoom: Bool) {
        let bounds = scrollView.bounds.size
        guard bounds.width > 0, bounds.height > 0 else { return }
        var fit = bounds
        if videoSize.width > 0, videoSize.height > 0 {
            let scale = min(bounds.width / videoSize.width, bounds.height / videoSize.height)
            fit = CGSize(width: floor(videoSize.width * scale), height: floor(videoSize.height * scale))
        }
        if resetZoom, scrollView.zoomScale != 1 { scrollView.setZoomScale(1, animated: false) }
        videoView.frame = CGRect(origin: .zero, size: fit)
        scrollView.contentSize = fit
        centerPicture()
    }

    private func centerPicture() {
        let bounds = scrollView.bounds.size
        var frame = videoView.frame
        frame.origin.x = frame.width < bounds.width ? (bounds.width - frame.width) / 2 : 0
        frame.origin.y = frame.height < bounds.height ? (bounds.height - frame.height) / 2 : 0
        videoView.frame = frame
    }

    @objc private func toggleZoom() {
        scrollView.setZoomScale(scrollView.zoomScale > 1.05 ? 1 : 2, animated: !UIAccessibility.isReduceMotionEnabled)
    }

    private final class SampleLayerView: UIView {
        override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
        var sampleLayer: AVSampleBufferDisplayLayer? { layer as? AVSampleBufferDisplayLayer }
    }
}
