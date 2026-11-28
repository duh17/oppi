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

    /// Shows `sample` as soon as it decodes. False when the renderer has failed and needs
    /// `clear()` and a keyframe before it decodes again.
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
        guard let renderer = videoView.sampleLayer?.sampleBufferRenderer,
              renderer.status != .failed, !renderer.requiresFlushToResumeDecoding else { return false }
        renderer.enqueue(sample)
        return renderer.status != .failed
    }

    /// Flushes the renderer and removes the picture: off screen, in the background, or before
    /// a new chain starts at a keyframe.
    func clear() {
        videoView.sampleLayer?.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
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
