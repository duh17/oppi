import Accessibility
import AVFoundation
import AVKit
import ImageIO
import UIKit
import UniformTypeIdentifiers
import WebKit

// MARK: - Image Viewport Sizing

enum ImagePresentationSurface: Equatable {
    case thumbnail
    case inlineProse
    case primaryMedia
    case fullscreen
}

struct ImagePresentationPolicy: Equatable {
    let surface: ImagePresentationSurface
    let minimumHeight: CGFloat
    let placeholderHeight: CGFloat
    let maximumHeight: CGFloat?
    let maxPixelSize: CGFloat
}

enum ImageViewportSizing {
    enum HeightMode: Equatable {
        case singleScreenFit
        case primaryMedia
    }

    static let minInlineHeight: CGFloat = 80
    static let defaultPlaceholderHeight: CGFloat = 160
    static let maxPrimaryTimelineHeight: CGFloat = 10_000
    private static let maxScreenFraction: CGFloat = 0.66
    private static let maxPrimaryScreenMultiplier: CGFloat = 1.2
    private static let fallbackScreenHeight: CGFloat = 844
    private static let minimumValidHeightToWidthRatio: CGFloat = 1.0 / 50.0
    private static let maximumValidHeightToWidthRatio: CGFloat = 50.0

    static func policy(for surface: ImagePresentationSurface, screenHeight: CGFloat?) -> ImagePresentationPolicy {
        switch surface {
        case .thumbnail:
            return ImagePresentationPolicy(
                surface: surface,
                minimumHeight: 80,
                placeholderHeight: 80,
                maximumHeight: 80,
                maxPixelSize: 512
            )
        case .inlineProse:
            return ImagePresentationPolicy(
                surface: surface,
                minimumHeight: minInlineHeight,
                placeholderHeight: defaultPlaceholderHeight,
                maximumHeight: maxHeight(for: .singleScreenFit, screenHeight: screenHeight),
                maxPixelSize: 1_600
            )
        case .primaryMedia:
            return ImagePresentationPolicy(
                surface: surface,
                minimumHeight: minInlineHeight,
                placeholderHeight: defaultPlaceholderHeight,
                maximumHeight: maxHeight(for: .primaryMedia, screenHeight: screenHeight),
                maxPixelSize: 1_600
            )
        case .fullscreen:
            return ImagePresentationPolicy(
                surface: surface,
                minimumHeight: minInlineHeight,
                placeholderHeight: defaultPlaceholderHeight,
                maximumHeight: nil,
                maxPixelSize: 2_400
            )
        }
    }

    static func validatedHeightToWidthRatio(_ ratio: CGFloat?) -> CGFloat? {
        guard let ratio,
              ratio.isFinite,
              ratio >= minimumValidHeightToWidthRatio,
              ratio <= maximumValidHeightToWidthRatio else {
            return nil
        }
        return ratio
    }

    static func validatedHeightToWidthRatio(width: CGFloat, height: CGFloat) -> CGFloat? {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        return validatedHeightToWidthRatio(height / width)
    }

    static func naturalHeight(
        forWidth width: CGFloat,
        heightToWidthRatio: CGFloat
    ) -> CGFloat {
        guard width.isFinite, width > 0,
              let validRatio = validatedHeightToWidthRatio(heightToWidthRatio) else {
            return minInlineHeight
        }

        return max(minInlineHeight, width * validRatio)
    }

    static func fittedHeight(
        forWidth width: CGFloat,
        aspectRatio: CGFloat,
        screenHeight: CGFloat?
    ) -> CGFloat {
        fittedHeight(
            forWidth: width,
            heightToWidthRatio: aspectRatio,
            surface: .inlineProse,
            screenHeight: screenHeight
        )
    }

    static func fittedHeight(
        forWidth width: CGFloat,
        heightToWidthRatio: CGFloat,
        surface: ImagePresentationSurface,
        screenHeight: CGFloat?
    ) -> CGFloat {
        let policy = policy(for: surface, screenHeight: screenHeight)
        let naturalHeight = naturalHeight(forWidth: width, heightToWidthRatio: heightToWidthRatio)
        let minimumHeight = max(minInlineHeight, policy.minimumHeight)
        let height = max(minimumHeight, naturalHeight)
        guard let maximumHeight = policy.maximumHeight else { return height }
        return min(maximumHeight, height)
    }

    static func maxHeight(for mode: HeightMode, screenHeight: CGFloat?) -> CGFloat {
        switch mode {
        case .singleScreenFit:
            let height = max(320, screenHeight ?? fallbackScreenHeight)
            return max(minInlineHeight, floor(height * maxScreenFraction))
        case .primaryMedia:
            let height = max(320, screenHeight ?? fallbackScreenHeight)
            return min(maxPrimaryTimelineHeight, max(minInlineHeight, floor(height * maxPrimaryScreenMultiplier)))
        }
    }
}

// MARK: - MIME Helpers

enum MediaMimeType {
    static func normalized(_ mimeType: String?) -> String? {
        guard let mimeType else { return nil }
        let trimmed = mimeType
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !trimmed.isEmpty else { return nil }
        return trimmed.split(separator: ";", maxSplits: 1).first.map(String.init)
    }

    /// Detect SVG content by checking the first non-whitespace bytes for an
    /// `<svg` tag, with or without an XML preamble.
    static func isSVGData(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        let prefix = data.prefix(4096)
        guard let start = String(data: prefix, encoding: .utf8)?.lowercased() else { return false }
        let trimmed = start.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<svg") {
            return true
        }
        if trimmed.hasPrefix("<?xml") {
            return trimmed.contains("<svg")
        }
        return false
    }

    /// True only when the data looks like a complete SVG document, not a
    /// truncated read-tool prefix that would fail in WebKit.
    static func isCompleteSVGData(_ data: Data) -> Bool {
        guard isSVGData(data),
              let content = String(data: data, encoding: .utf8) else { return false }
        return content.range(of: "</svg>", options: .caseInsensitive) != nil
    }

    /// Reject image byte prefixes that ImageIO can partially decode by filling
    /// missing JPEG scanlines with gray. Unknown formats are left to ImageIO.
    static func isCompleteImageData(_ data: Data, mimeType: String?) -> Bool {
        guard !data.isEmpty else { return false }

        switch normalized(mimeType) {
        case "image/jpeg", "image/jpg":
            return !hasPrefix(data, [0xFF, 0xD8]) || hasSuffix(data, [0xFF, 0xD9])
        case "image/png":
            return !hasPrefix(data, pngSignature) || hasSuffix(data, pngIENDTrailer)
        case "image/gif":
            return !isGIFData(data) || hasSuffix(data, [0x3B])
        case "image/webp":
            return !isRIFFWebPData(data) || hasCompleteRIFFLength(data)
        case "image/svg+xml":
            return !isSVGData(data) || isCompleteSVGData(data)
        default:
            if hasPrefix(data, [0xFF, 0xD8]) {
                return hasSuffix(data, [0xFF, 0xD9])
            }
            if hasPrefix(data, pngSignature) {
                return hasSuffix(data, pngIENDTrailer)
            }
            if isGIFData(data) {
                return hasSuffix(data, [0x3B])
            }
            if isRIFFWebPData(data) {
                return hasCompleteRIFFLength(data)
            }
            if isSVGData(data) {
                return isCompleteSVGData(data)
            }
            return true
        }
    }

    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private static let pngIENDTrailer: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82]

    private static func hasPrefix(_ data: Data, _ bytes: [UInt8]) -> Bool {
        data.count >= bytes.count && Array(data.prefix(bytes.count)) == bytes
    }

    private static func hasSuffix(_ data: Data, _ bytes: [UInt8]) -> Bool {
        data.count >= bytes.count && Array(data.suffix(bytes.count)) == bytes
    }

    private static func isGIFData(_ data: Data) -> Bool {
        hasPrefix(data, Array("GIF87a".utf8)) || hasPrefix(data, Array("GIF89a".utf8))
    }

    private static func isRIFFWebPData(_ data: Data) -> Bool {
        data.count >= 12
            && hasPrefix(data, Array("RIFF".utf8))
            && Array(data.dropFirst(8).prefix(4)) == Array("WEBP".utf8)
    }

    private static func hasCompleteRIFFLength(_ data: Data) -> Bool {
        guard data.count >= 12 else { return false }
        let header = Array(data.prefix(8))
        let declaredSize = Int(header[4])
            | (Int(header[5]) << 8)
            | (Int(header[6]) << 16)
            | (Int(header[7]) << 24)
        return declaredSize >= 4 && data.count >= declaredSize + 8
    }

    /// Extract the SVG aspect ratio from the root `viewBox` when present,
    /// otherwise fall back to root `width` / `height` attributes.
    static func extractSVGViewBoxAspectRatio(_ data: Data) -> CGFloat? {
        guard let content = String(data: data.prefix(8_192), encoding: .utf8),
              let start = content.range(of: "<svg", options: .caseInsensitive)?.lowerBound,
              let end = content[start...].firstIndex(of: ">") else {
            return nil
        }

        let openingTag = String(content[start...end])
        if let ratio = extractSVGViewBoxAspectRatio(fromOpeningTag: openingTag) {
            return ratio
        }

        guard let widthValue = svgAttribute("width", in: openingTag),
              let heightValue = svgAttribute("height", in: openingTag),
              let width = svgLength(widthValue), width > 0,
              let height = svgLength(heightValue), height > 0 else {
            return nil
        }

        return width / height
    }

    private static func extractSVGViewBoxAspectRatio(fromOpeningTag openingTag: String) -> CGFloat? {
        let pattern = /viewBox\s*=\s*["']?[-\d.]+\s+[-\d.]+\s+([-\d.]+)\s+([-\d.]+)/
        guard let match = openingTag.firstMatch(of: pattern),
              let width = Double(match.output.1), width > 0,
              let height = Double(match.output.2), height > 0 else {
            return nil
        }
        return CGFloat(width / height)
    }

    private static func svgAttribute(_ name: String, in openingTag: String) -> String? {
        let escapedName = NSRegularExpression.escapedPattern(for: name)
        let pattern = "(?i)(?:^|\\s)\(escapedName)\\s*=\\s*(['\"])(.*?)\\1"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let searchRange = NSRange(openingTag.startIndex..., in: openingTag)
        guard let match = regex.firstMatch(in: openingTag, range: searchRange),
              let valueRange = Range(match.range(at: 2), in: openingTag) else {
            return nil
        }
        return String(openingTag[valueRange])
    }

    private static func svgLength(_ rawValue: String) -> CGFloat? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasSuffix("%") else { return nil }

        let scanner = Scanner(string: trimmed)
        scanner.locale = Locale(identifier: "en_US_POSIX")
        guard let value = scanner.scanDouble(), value > 0 else { return nil }
        return CGFloat(value)
    }

    static func isSupportedImageMimeType(_ mimeType: String?) -> Bool {
        switch normalized(mimeType) {
        case "image/png", "image/jpeg", "image/jpg", "image/gif", "image/webp",
             "image/bmp", "image/tiff", "image/svg+xml", "image/x-icon",
             "image/vnd.microsoft.icon", "image/heic", "image/heif":
            return true
        default:
            return false
        }
    }

    static func safeImageMimeType(_ mimeType: String?, fallback: String = "image/png") -> String {
        let normalizedMimeType = normalized(mimeType)
        return isSupportedImageMimeType(normalizedMimeType) ? normalizedMimeType ?? fallback : fallback
    }

    static func imageMimeType(forPathExtension pathExtension: String?) -> String? {
        FileKindTable.mimeType(forExtension: pathExtension, prefix: "image/")
    }

    static func audioMimeType(forPathExtension pathExtension: String?) -> String? {
        FileKindTable.mimeType(forExtension: pathExtension, prefix: "audio/")
    }

    static func videoMimeType(forPathExtension pathExtension: String?) -> String? {
        FileKindTable.mimeType(forExtension: pathExtension, prefix: "video/")
    }

    static func preferredFileExtension(forAudio mimeType: String?, fallbackPathExtension: String? = nil) -> String {
        if let fallback = sanitizedPathExtension(fallbackPathExtension) {
            return fallback
        }

        switch normalized(mimeType) {
        case "audio/mpeg": return "mp3"
        case "audio/wav": return "wav"
        case "audio/aiff": return "aiff"
        case "audio/x-caf": return "caf"
        case "audio/ogg": return "ogg"
        case "audio/flac": return "flac"
        case "audio/opus": return "opus"
        default: return "m4a"
        }
    }

    static func preferredFileExtension(forVideo mimeType: String?, fallbackPathExtension: String? = nil) -> String {
        if let fallback = sanitizedPathExtension(fallbackPathExtension) {
            return fallback
        }

        switch normalized(mimeType) {
        case "video/quicktime": return "mov"
        case "video/webm": return "webm"
        case "video/x-msvideo": return "avi"
        default: return "mp4"
        }
    }

    private static func sanitizedPathExtension(_ pathExtension: String?) -> String? {
        guard let pathExtension else { return nil }
        let trimmed = pathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()
        guard !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

// MARK: - Image Inspection

enum ImageMediaInspector {
    struct Info {
        let normalizedMimeType: String?
        let isAnimated: Bool
        let pixelSize: CGSize?

        var aspectRatio: CGFloat? {
            guard let pixelSize, pixelSize.width > 0, pixelSize.height > 0 else { return nil }
            return pixelSize.width / pixelSize.height
        }

        /// SVG needs WebKit. Animated GIF and APNG play on `UIImageView`.
        var prefersWebRenderer: Bool {
            normalizedMimeType == "image/svg+xml"
        }
    }

    static func inspect(data: Data, mimeType: String?) -> Info {
        let hintedMimeType = MediaMimeType.normalized(mimeType)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            // CoreGraphics doesn't understand this format. Check whether it's
            // SVG (which needs a WebKit renderer) or truly undecodable.
            let isSVG = MediaMimeType.isSVGData(data)
            return Info(
                normalizedMimeType: isSVG ? "image/svg+xml" : hintedMimeType,
                isAnimated: false,
                pixelSize: nil
            )
        }

        // Image URLs are not reliable type evidence: session-file names live
        // in a query item, caches retain bytes only, and remote URLs may have
        // no extension. Prefer ImageIO's byte-derived UTI, then normalize its
        // MIME through UniformTypeIdentifiers before falling back to the hint.
        let detectedMimeType = CGImageSourceGetType(source).flatMap { sourceType in
            UTType(sourceType as String)?.preferredMIMEType
        }
        let normalizedMimeType = MediaMimeType.normalized(detectedMimeType) ?? hintedMimeType
        let frameCount = CGImageSourceGetCount(source)
        let pixelSize: CGSize?
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
           let height = properties[kCGImagePropertyPixelHeight] as? CGFloat,
           width > 0,
           height > 0 {
            pixelSize = CGSize(width: width, height: height)
        } else {
            pixelSize = nil
        }

        return Info(
            normalizedMimeType: normalizedMimeType,
            isAnimated: frameCount > 1,
            pixelSize: pixelSize
        )
    }

    static func downsampledImage(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return UIImage(data: data)
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(maxPixelSize.rounded())),
        ]

        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            return UIImage(cgImage: cgImage)
        }

        return UIImage(data: data)
    }
}

/// Plays one GIF or APNG frame at a time on an image view.
///
/// ImageIO owns timing and disposal. The image view's `scaleAspectFit` keeps
/// the ratio. A stopped gate ends the background animator on the next frame.
@MainActor
enum AnimatedImagesPlaybackSetting {
    #if DEBUG
    static var overrideForTesting: Bool?
    #endif

    static var isEnabled: Bool {
        #if DEBUG
        if let overrideForTesting { return overrideForTesting }
        #endif
        return AccessibilitySettings.animatedImagesEnabled
    }
}

@MainActor
final class InlineAnimatedRasterPlayback {
    private weak var imageView: UIImageView?
    private var generation = 0
    private var gate: RasterPlaybackGate?

    func start(data: Data, imageView: UIImageView, maxPixelSize: CGFloat) {
        stop()
        self.imageView = imageView
        imageView.contentMode = .scaleAspectFit
        imageView.image = ImageMediaInspector.downsampledImage(data: data, maxPixelSize: maxPixelSize)
        guard AnimatedImagesPlaybackSetting.isEnabled else { return }

        generation += 1
        let token = generation
        let gate = RasterPlaybackGate()
        self.gate = gate
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = CGAnimateImageDataWithBlock(data as CFData, nil) { _, cgImage, stop in
                if gate.stopped {
                    stop.pointee = true
                    return
                }
                let frame = UIImage(cgImage: cgImage)
                Task { @MainActor [weak self] in
                    guard let self, self.generation == token, !gate.stopped else {
                        gate.stopped = true
                        return
                    }
                    self.imageView?.image = frame
                }
            }
        }
    }

    func stop() {
        generation += 1
        gate?.stopped = true
        gate = nil
    }
}

/// Image view that plays GIF or APNG bytes without a web view.
@MainActor
final class InlineAnimatedRasterView: UIImageView {
    private let playback = InlineAnimatedRasterPlayback()
    private var sourceData: Data?
    private var sourceIdentity: String?
    private var maxPixelSize: CGFloat = 1_600
    nonisolated(unsafe) private var animatedImagesObserver: NSObjectProtocol?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentMode = .scaleAspectFit
        clipsToBounds = true
        isUserInteractionEnabled = true
        // "queue: .main" so an accessibility change posted from any thread runs
        // this view's main-actor work on the main thread instead of trapping.
        animatedImagesObserver = NotificationCenter.default.addObserver(
            forName: AccessibilitySettings.animatedImagesEnabledDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.animatedImagesSettingChanged() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        if let animatedImagesObserver { NotificationCenter.default.removeObserver(animatedImagesObserver) }
    }

    func display(data: Data, maxPixelSize: CGFloat) {
        let nextIdentity = "\(data.count)-\(maxPixelSize)-\(data.prefix(16))-\(data.suffix(16))"
        if nextIdentity == sourceIdentity, image != nil { return }
        sourceIdentity = nextIdentity
        sourceData = data
        self.maxPixelSize = maxPixelSize
        playback.start(data: data, imageView: self, maxPixelSize: maxPixelSize)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            playback.stop()
            sourceIdentity = nil
        } else if let sourceData {
            playback.start(data: sourceData, imageView: self, maxPixelSize: maxPixelSize)
        }
    }

    func stop() {
        playback.stop()
    }

    private func animatedImagesSettingChanged() {
        guard let sourceData else { return }
        playback.start(data: sourceData, imageView: self, maxPixelSize: maxPixelSize)
    }
}

private final class RasterPlaybackGate: @unchecked Sendable {
    var stopped = false
}

// MARK: - Animated Image Web View

/// Image bytes drawn by a `SandboxWebHost` image web view: loaded once the
/// view has a window and a size, and not again for the same bytes unless asked.
final class AnimatedImageWebContainerView: UIView {
    private let webView: ReviewCommentWKWebView
    private let navigationDelegate = SandboxImageNavigationDelegate()
    private var pendingDataURLString: String?
    private var isPendingContentLoaded = false
    private(set) var isRenderReady = false
    var onRenderStateChange: (() -> Void)?
    /// A page that failed to load, or whose web content process ended. After
    /// a process end the view reloads on its own; this only lets the caller
    /// cover the page meanwhile.
    var onLoadFailure: (() -> Void)?

    /// Hides the page while the view stays in place.
    var isRendererHidden: Bool {
        get { webView.isHidden }
        set { webView.isHidden = newValue }
    }

    override init(frame: CGRect) {
        self.webView = SandboxWebHost.makeImageWebView(ReviewCommentWKWebView.init(frame:configuration:))
        super.init(frame: frame)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        loadPendingContentIfReady()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        loadPendingContentIfReady()
    }

    func snapshotRenderedImage() async throws -> UIImage {
        guard isRenderReady else {
            throw PaperMarkupCanvasSession.SnapshotError.notReady
        }
        return try await withCheckedThrowingContinuation { continuation in
            webView.takeSnapshot(with: nil) { image, error in
                continuation.resume(with: PaperMarkupCanvasSession.renderedSnapshot(image: image, error: error))
            }
        }
    }

    func markRenderReadyForTesting() {
        setRenderReady(true)
    }

    var webViewForTesting: WKWebView { webView }

    /// Loads the current bytes again, now if the view can draw, else once it can.
    func reload() {
        isPendingContentLoaded = false
        loadPendingContentIfReady()
    }

    /// Forgets the bytes, so the next `apply` loads even if they match.
    func clear() {
        isPendingContentLoaded = false
        pendingDataURLString = nil
        setRenderReady(false)
    }

    #if DEBUG
    var pendingDataURLStringForTesting: String? { pendingDataURLString }
    #endif

    func apply(dataURLString: String) {
        guard dataURLString != pendingDataURLString else {
            loadPendingContentIfReady()
            return
        }
        isPendingContentLoaded = false
        pendingDataURLString = dataURLString
        setRenderReady(false)
        loadPendingContentIfReady()
    }

    private func setRenderReady(_ ready: Bool) {
        guard isRenderReady != ready else { return }
        isRenderReady = ready
        onRenderStateChange?()
    }

    private func loadPendingContentIfReady() {
        guard window != nil,
              bounds.width > 0,
              bounds.height > 0,
              webView.bounds.width > 0,
              webView.bounds.height > 0,
              let dataURLString = pendingDataURLString,
              !isPendingContentLoaded else {
            return
        }

        isPendingContentLoaded = true
        setRenderReady(false)
        webView.loadHTMLString(Self.makeHTML(dataURLString: dataURLString), baseURL: nil)
    }

    private static func makeHTML(dataURLString: String) -> String {
        """
        <!doctype html>
        <html>
        <head>
          <meta name=\"viewport\" content=\"width=device-width, initial-scale=1, maximum-scale=1, viewport-fit=cover\">
          <meta http-equiv="Content-Security-Policy" content="\(SandboxWebHost.imageContentSecurityPolicy)">
          <style>
            html, body {
              margin: 0;
              padding: 0;
              background: transparent;
              overflow: hidden;
              width: 100%;
              height: 100%;
            }
            body {
              display: flex;
              align-items: center;
              justify-content: center;
            }
            img {
              display: block;
              max-width: 100%;
              max-height: 100%;
              width: 100%;
              height: 100%;
              object-fit: contain;
            }
          </style>
        </head>
        <body>
          <img src=\"\(dataURLString)\" />
        </body>
        </html>
        """
    }

    private func setupViews() {
        backgroundColor = .clear
        clipsToBounds = true

        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.alwaysBounceVertical = false
        webView.scrollView.alwaysBounceHorizontal = false
        webView.scrollView.bounces = false
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        // Under a bar, these blur and darken the edge of a picture that never scrolls.
        webView.scrollView.topEdgeEffect.isHidden = true
        webView.scrollView.bottomEdgeEffect.isHidden = true
        webView.scrollView.leftEdgeEffect.isHidden = true
        webView.scrollView.rightEdgeEffect.isHidden = true
        webView.isUserInteractionEnabled = false
        webView.navigationDelegate = navigationDelegate
        navigationDelegate.onDidFinish = { [weak self] in
            self?.setRenderReady(true)
        }
        navigationDelegate.onDidFail = { [weak self] _ in
            self?.setRenderReady(false)
            self?.onLoadFailure?()
        }
        navigationDelegate.onWebContentProcessDidTerminate = { [weak self] in
            guard let self else { return }
            // Implementing this callback turns off WebKit's own reload, so
            // the view reloads for every caller. The caller hears first so it
            // can cover the page; a `reload()` it makes counts as this one.
            setRenderReady(false)
            isPendingContentLoaded = false
            onLoadFailure?()
            loadPendingContentIfReady()
        }

        addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.topAnchor.constraint(equalTo: topAnchor),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
}

// MARK: - Fullscreen Data Image Preview

@MainActor
enum FullScreenImageDataPreviewPresenter {
    /// Presents the preview for `view`, from its own window.
    static func present(data: Data, mimeType: String?, title: String = "Preview", near view: UIView) {
        guard let presenter = Router.presenter(near: view) else { return }
        present(data: data, mimeType: mimeType, title: title, from: presenter, page: view.nearestViewController)
    }

    /// `page`: the screen that shows the image, when `presenter` is only what its window lets present.
    static func present(
        data: Data, mimeType: String?, title: String = "Preview", from presenter: UIViewController, page: UIViewController? = nil
    ) {
        // Resolve before presenting. The sheet's later presenter chain is not
        // a reliable path back to the chat composer destination.
        let destination = ComposerCanvasDestinationResolver.resolve(from: presenter)
        if ChatReaderOpenLookup.open(
            .imageData(data, mimeType: mimeType),
            from: presenter
        ) {
            return
        }
        ImagePreviewPresentationCoordinator.present(
            FullScreenImageDataPreviewViewController.makeSlideDownController(
                data: data,
                mimeType: mimeType,
                title: title,
                prefersFullScreenOverlay: AdaptiveWidth.windowIsWide(presenter.view),
                addToChatDestination: destination
            ),
            from: presenter,
            page: page
        )
    }
}

final class FullScreenImageDataPreviewViewController: UIViewController, UIScrollViewDelegate {
    enum PresentationMode {
        case sheet
        case embedded(onDismiss: @MainActor @Sendable () -> Void)
        /// The page of a file viewer, whose bar has Back, the name and Share, and which takes the swipes.
        case page
    }

    private let data: Data
    private let mimeType: String?
    private let previewTitle: String
    private let presentationMode: PresentationMode
    private let addToChatDestination: ComposerCanvasDestination?
    private var palette: ThemePalette
    private let scrollView = UIScrollView()
    private let containerView = AnimatedImageWebContainerView()
    private var swipeDismissHandler: HorizontalBackSwipeGestureInstaller?
    private var annotateButton: UIButton?
    private var isSnapshotting = false
    private(set) var didDismissAfterCanvasDeliveryForTesting = false
    nonisolated(unsafe) private var themeObserver: NSObjectProtocol?
    nonisolated(unsafe) private var animatedImagesObserver: NSObjectProtocol?

    init(
        data: Data,
        mimeType: String?,
        title: String,
        presentationMode: PresentationMode = .sheet,
        addToChatDestination: ComposerCanvasDestination? = nil
    ) {
        self.data = data
        self.mimeType = mimeType
        self.previewTitle = title
        self.presentationMode = presentationMode
        self.addToChatDestination = addToChatDestination
        self.palette = ThemeRuntimeState.currentThemeID().palette
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
        if let animatedImagesObserver { NotificationCenter.default.removeObserver(animatedImagesObserver) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        themeObserver = NotificationCenter.default.addObserver(
            forName: .oppiThemeDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleThemeChangeNotification() }
        }
        animatedImagesObserver = NotificationCenter.default.addObserver(
            forName: AccessibilitySettings.animatedImagesEnabledDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.animatedImagesSettingChanged() }
        }
        view.backgroundColor = backdrop
        view.accessibilityLabel = previewTitle
        containerView.isAccessibilityElement = true
        containerView.accessibilityLabel = String(localized: "Image")
        containerView.accessibilityTraits = .image
        containerView.accessibilityIdentifier = "imageViewer.drawing"
        containerView.onRenderStateChange = { [weak self] in
            self?.updateAnnotateAvailability()
        }
        if !isPage {
            setupNavigationChrome()
            setupSwipeDismiss()
        }
        setupScrollView()
        setupPreviewView()
        setupFloatingAnnotateButton()
        setupDoubleTap()
        loadPreview()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        containerView
    }

    private var isPage: Bool {
        if case .page = presentationMode { true } else { false }
    }

    /// A page has its file viewer's ground, so the bar stands on the same one.
    private var backdrop: UIColor { isPage ? palette.ui.bg : palette.ui.bgDark }

    private var dismissMode: FullScreenViewerNavigationChrome.DismissMode {
        switch presentationMode {
        case .sheet:
            return .modal
        case .embedded, .page:
            return .embedded
        }
    }

    private func setupNavigationChrome() {
        navigationItem.leftBarButtonItem = FullScreenViewerNavigationChrome.makeDismissButton(
            mode: dismissMode,
            target: self,
            action: #selector(dismissTapped),
            palette: palette,
            accessibilityIdentifier: dismissMode == .embedded
                ? "fullscreen-image-data.back"
                : "fullscreen-image-data.dismiss"
        )
    }

    private func setupFloatingAnnotateButton() {
        if let annotateButton {
            FullScreenFloatingControlChrome.updateStandaloneButton(annotateButton, palette: palette)
            updateAnnotateAvailability()
            return
        }
        let button = FullScreenFloatingControlChrome.makeStandaloneButton(
            systemImage: PaperMarkupCanvasSession.AnnotateAction.systemImage,
            accessibilityLabel: PaperMarkupCanvasSession.AnnotateAction.title,
            accessibilityIdentifier: PaperMarkupCanvasSession.AnnotateAction.dataViewerIdentifier,
            palette: palette
        )
        button.addTarget(self, action: #selector(annotateTapped), for: .touchUpInside)
        annotateButton = button
        view.addSubview(button)
        FullScreenFloatingControlChrome.pinStandaloneButton(button, to: view, leading: true)
        view.bringSubviewToFront(button)
        updateAnnotateAvailability()
    }

    private func setupSwipeDismiss() {
        let handler = HorizontalBackSwipeGestureInstaller(
            onBack: { [weak self] in
                self?.performDismiss()
            },
            direction: dismissMode.gestureDirection
        )
        handler.install(on: view)
        swipeDismissHandler = handler
    }

    private func setupScrollView() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 6.0
        scrollView.delegate = self
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.backgroundColor = backdrop
        scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(scrollView)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func setupPreviewView() {
        containerView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(containerView)

        NSLayoutConstraint.activate([
            containerView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            containerView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            containerView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            containerView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            containerView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            containerView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
        ])
    }

    private func setupDoubleTap() {
        DoubleTapZoom.install(on: scrollView, target: self, action: #selector(handleDoubleTap(_:)))
    }

    private func loadPreview() {
        containerView.apply(dataURLString: previewDataURLString())
    }

    /// A moving picture holds its first frame while Animate Images is off,
    /// as the card did; SVG and animation share the page.
    private func previewDataURLString() -> String {
        let normalizedMimeType = MediaMimeType.safeImageMimeType(mimeType, fallback: "image/svg+xml")
        let info = ImageMediaInspector.inspect(data: data, mimeType: normalizedMimeType)
        if info.isAnimated, !info.prefersWebRenderer, !AnimatedImagesPlaybackSetting.isEnabled,
           let still = ImageMediaInspector.downsampledImage(data: data, maxPixelSize: 16_384)?.pngData() {
            return "data:image/png;base64,\(still.base64EncodedString())"
        }
        return "data:\(normalizedMimeType);base64,\(data.base64EncodedString())"
    }

    private func animatedImagesSettingChanged() {
        containerView.apply(dataURLString: previewDataURLString())
    }

    private func handleThemeChangeNotification() {
        let themeID = ThemeRuntimeState.currentThemeID()
        palette = themeID.palette
        let interfaceStyle: UIUserInterfaceStyle = themeID.preferredColorScheme == .light ? .light : .dark
        overrideUserInterfaceStyle = interfaceStyle
        if !isPage {
            navigationController?.overrideUserInterfaceStyle = interfaceStyle
            navigationController?.view.backgroundColor = palette.ui.bgDark
            setupNavigationChrome()
        }
        view.backgroundColor = backdrop
        scrollView.backgroundColor = backdrop
        setupFloatingAnnotateButton()
    }

    /// The opener's destination wins; a page finds its chat when Annotate is
    /// tapped, as a sheet fixes it when it opens.
    private func annotateDestination() -> ComposerCanvasDestination? {
        if let addToChatDestination { return addToChatDestination }
        return isPage ? ComposerCanvasDestinationResolver.resolve(from: self) : nil
    }

    @objc private func dismissTapped() {
        performDismiss()
    }

    private func performDismiss() {
        switch presentationMode {
        case .sheet:
            dismiss(animated: true)
        case .embedded(let onDismiss):
            onDismiss()
        case .page:
            break
        }
    }

    @objc private func annotateTapped() {
        guard containerView.isRenderReady, !isSnapshotting else { return }
        isSnapshotting = true
        updateAnnotateAvailability()
        Task { @MainActor [self] in
            defer {
                isSnapshotting = false
                updateAnnotateAvailability()
            }
            do {
                let image = try await containerView.snapshotRenderedImage()
                PaperMarkupCanvasHostController.present(
                    image: PaperMarkupCanvasSession.copiedImage(from: image),
                    from: self,
                    destination: annotateDestination(),
                    onDeliveryAccepted: { [weak self] in
                        self?.handleAnnotateDeliveryAccepted()
                    }
                )
            } catch {
                presentPaperMarkupSnapshotFailure(error)
            }
        }
    }

    private func updateAnnotateAvailability() {
        annotateButton?.isEnabled = containerView.isRenderReady && !isSnapshotting
    }

    var annotateSourceForTesting: PaperMarkupCanvasSession.AnnotateSource {
        PaperMarkupCanvasSession.annotateSource(for: .svg)
    }

    var floatingAnnotateButtonForTesting: UIButton? {
        annotateButton
    }

    func makeAnnotateHostForTesting() -> PaperMarkupCanvasHostController {
        PaperMarkupCanvasHostController.makeFullScreenController(
            image: UIImage(),
            destination: annotateDestination(),
            onDeliveryAccepted: { [weak self] in
                self?.handleAnnotateDeliveryAccepted()
            }
        )
    }

    private func handleAnnotateDeliveryAccepted() {
        didDismissAfterCanvasDeliveryForTesting = true
        presentingViewController?.dismiss(animated: true)
    }

    var isShowingSnapshotProgressForTesting: Bool { isSnapshotting }

    #if DEBUG
    var previewDataURLForTesting: String? { containerView.pendingDataURLStringForTesting }
    #endif

    func markRenderReadyForTesting() {
        containerView.markRenderReadyForTesting()
        updateAnnotateAvailability()
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        toggleZoom(at: gesture.location(in: containerView))
    }

    private func toggleZoom(at pointInPreview: CGPoint, animated: Bool? = nil) {
        DoubleTapZoom.toggle(
            in: scrollView,
            tapInContent: pointInPreview,
            fitScale: scrollView.minimumZoomScale,
            animated: animated
        )
    }

#if DEBUG
    func debugToggleZoomForTesting(at pointInPreview: CGPoint) {
        toggleZoom(at: pointInPreview, animated: false)
    }
#endif
}

extension FullScreenImageDataPreviewViewController {
    static func makeSlideDownController(
        data: Data,
        mimeType: String?,
        title: String,
        prefersFullScreenOverlay: Bool = false,
        addToChatDestination: ComposerCanvasDestination? = nil
    ) -> UIViewController {
        let themeID = ThemeRuntimeState.currentThemeID()
        let viewer = FullScreenImageDataPreviewViewController(
            data: data,
            mimeType: mimeType,
            title: title,
            addToChatDestination: addToChatDestination
        )
        let navigation = ImagePreviewNavigationController(rootViewController: viewer)
        navigation.view.backgroundColor = themeID.palette.ui.bgDark

        if prefersFullScreenOverlay {
            navigation.modalPresentationStyle = .overFullScreen
            navigation.modalTransitionStyle = .coverVertical
        } else {
            navigation.modalPresentationStyle = .pageSheet
            if let sheet = navigation.sheetPresentationController {
                sheet.detents = [.large()]
                sheet.prefersGrabberVisible = true
            }
        }

        navigation.overrideUserInterfaceStyle = themeID.preferredColorScheme == .light ? .light : .dark
        return navigation
    }
}

// MARK: - Data Image Preview

/// Image bytes at the width the view gets and their natural height, with
/// 8 pt corners: a still image, GIF or APNG playback, or SVG (and other
/// formats only WebKit draws) in a locked-down web view. A tap opens the
/// full-screen viewer, or the chat reader when one is up. While the bytes
/// decode, and when they cannot, a placeholder box stands in. A version of
/// a picture in Git.
@MainActor
final class DataImagePreviewView: UIView {
    private enum Content: Sendable {
        case still(UIImage, aspectRatio: CGFloat?)
        case animatedRaster(aspectRatio: CGFloat?, mimeType: String?)
        case web(dataURL: String, aspectRatio: CGFloat?, mimeType: String)
        case failure
    }

    private let data: Data
    private let maxPixelSize: CGFloat
    /// What a tap opens: the decoded still, else the bytes as `mimeType`.
    private var tapPayload: (UIImage?, String?) = (nil, nil)

    init(data: Data, mimeType: String?, maxPixelSize: CGFloat) {
        self.data = data
        self.maxPixelSize = maxPixelSize
        super.init(frame: .zero)
        showPlaceholder(failed: false)
        Task { [weak self, data] in
            let content = await Task.detached(priority: .userInitiated) {
                Self.content(data: data, mimeType: mimeType, maxPixelSize: maxPixelSize)
            }.value
            self?.show(content)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    nonisolated private static func content(data: Data, mimeType: String?, maxPixelSize: CGFloat) -> Content {
        let info = ImageMediaInspector.inspect(data: data, mimeType: mimeType)
        let aspectRatio = info.aspectRatio ?? MediaMimeType.extractSVGViewBoxAspectRatio(data)
        if info.isAnimated, !info.prefersWebRenderer {
            return .animatedRaster(aspectRatio: aspectRatio, mimeType: info.normalizedMimeType)
        }
        if info.prefersWebRenderer {
            let webMimeType = MediaMimeType.safeImageMimeType(info.normalizedMimeType, fallback: "image/svg+xml")
            return .web(dataURL: dataURL(data, webMimeType), aspectRatio: aspectRatio, mimeType: webMimeType)
        }
        if let image = ImageMediaInspector.downsampledImage(data: data, maxPixelSize: maxPixelSize) {
            return .still(image, aspectRatio: aspectRatio)
        }
        if MediaMimeType.isSupportedImageMimeType(info.normalizedMimeType) {
            let webMimeType = MediaMimeType.safeImageMimeType(info.normalizedMimeType)
            return .web(dataURL: dataURL(data, webMimeType), aspectRatio: aspectRatio, mimeType: webMimeType)
        }
        return .failure
    }

    nonisolated private static func dataURL(_ data: Data, _ mimeType: String) -> String {
        "data:\(mimeType);base64,\(data.base64EncodedString())"
    }

    private func show(_ content: Content) {
        let view: UIView
        let aspectRatio: CGFloat?
        switch content {
        case .failure:
            showPlaceholder(failed: true)
            return
        case .still(let image, let ratio):
            let imageView = UIImageView(image: image)
            imageView.contentMode = .scaleAspectFit
            view = imageView
            // A still image keeps its own proportions when the file names none.
            aspectRatio = ratio ?? (image.size.height > 0 ? image.size.width / image.size.height : nil)
            tapPayload = (image, nil)
        case .animatedRaster(let ratio, let mimeType):
            let raster = InlineAnimatedRasterView(frame: .zero)
            raster.display(data: data, maxPixelSize: maxPixelSize)
            view = raster
            aspectRatio = ratio
            tapPayload = (nil, mimeType)
        case .web(let dataURL, let ratio, let mimeType):
            let web = AnimatedImageWebContainerView()
            web.apply(dataURLString: dataURL)
            view = web
            aspectRatio = ratio
            tapPayload = (nil, mimeType)
        }
        subviews.forEach { $0.removeFromSuperview() }
        // The width comes from the page and the height from the proportions;
        // an image view's pixel size must not push on the layout around it
        // (it squeezed the iPad file tree beside the page to its minimum).
        for axis in [NSLayoutConstraint.Axis.horizontal, .vertical] {
            view.setContentCompressionResistancePriority(.defaultLow, for: axis)
            view.setContentHuggingPriority(.defaultLow, for: axis)
        }
        view.layer.cornerRadius = 8
        view.clipsToBounds = true
        view.isUserInteractionEnabled = true
        view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(openFullScreen)))
        pin(view)
        // This view is the VoiceOver stop, as the chat's markdown image is:
        // the renderer inside it would be a second, unactivatable stop.
        isAccessibilityElement = true
        accessibilityIdentifier = "fileViewer.image.open"
        accessibilityLabel = String(localized: "Image")
        accessibilityHint = String(localized: "Opens image full screen")
        accessibilityTraits = [.image, .button]
        accessibilityElementsHidden = true
        if let aspectRatio, aspectRatio > 0 {
            view.heightAnchor.constraint(equalTo: view.widthAnchor, multiplier: 1 / aspectRatio).isActive = true
        } else {
            view.heightAnchor.constraint(equalToConstant: 160).isActive = true
        }
    }

    /// The rounded box shown while decoding (a spinner) and when the bytes
    /// are no image (a broken-image mark and a caption). Neither opens
    /// anything, so neither is a button.
    private func showPlaceholder(failed: Bool) {
        subviews.forEach { $0.removeFromSuperview() }
        isAccessibilityElement = false
        accessibilityIdentifier = nil
        accessibilityLabel = nil
        accessibilityHint = nil
        accessibilityTraits = []
        accessibilityElementsHidden = false
        let box = UIView()
        let palette = ThemeRuntimeState.currentPalette()
        box.backgroundColor = palette.ui.bgHighlight
        box.layer.cornerRadius = 8
        let content: UIView
        if failed {
            let comment = palette.ui.comment
            let icon = UIImageView(image: .scaledSymbol("photo.badge.exclamationmark", style: .caption1, color: comment))
            let label = UILabel()
            label.text = String(localized: "Image preview unavailable")
            label.font = .preferredFont(forTextStyle: .caption2)
            label.adjustsFontForContentSizeCategory = true
            label.textColor = comment
            let stack = UIStackView(arrangedSubviews: [icon, label])
            stack.axis = .vertical
            stack.alignment = .center
            stack.spacing = 4
            content = stack
        } else {
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            content = spinner
        }
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        pin(box)
        NSLayoutConstraint.activate([
            box.heightAnchor.constraint(equalToConstant: ImageViewportSizing.defaultPlaceholderHeight),
            content.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            content.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
    }

    private func pin(_ view: UIView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @objc private func openFullScreen() {
        switch tapPayload {
        case (let image?, _):
            FullScreenImageViewController.present(image: UIImage(data: data) ?? image, near: self)
        case (nil, let mimeType):
            FullScreenImageDataPreviewPresenter.present(data: data, mimeType: mimeType, near: self)
        }
    }

    /// VoiceOver's double tap runs the same action as a touch tap.
    override func accessibilityActivate() -> Bool {
        guard isAccessibilityElement else { return false }
        openFullScreen()
        return true
    }
}

/// AVKit's transition completion is MainActor-isolated; the delegate method is
/// not. This box lets the completion call back without a sendability error.
enum MediaPlaybackFullScreenResumePolicy {
    /// AVKit pauses on dismiss. Resume only when the inline host is still
    /// attached; a detached or cancelled player must not keep playing audio.
    static func shouldResumePlayback(
        cancelled: Bool,
        isPlayingNow: Bool,
        hostIsAttached: Bool
    ) -> Bool {
        !cancelled && isPlayingNow && hostIsAttached
    }

    /// Committed dismiss with a detached host must stop audio even if AVKit
    /// never paused and teardown is waiting on a later hide.
    static func shouldPausePlayback(
        cancelled: Bool,
        hostIsAttached: Bool
    ) -> Bool {
        !cancelled && !hostIsAttached
    }
}

struct FullScreenEndHandoff: @unchecked Sendable {
    let onDidEnd: ((Bool) -> Void)?
    let onTransitionFinished: (() -> Void)?

    func complete(cancelled: Bool, player: AVPlayer?, isPlayingNow: Bool, hostIsAttached: Bool) {
        if WorkspaceMediaOverlayNavigationPolicy.shouldEndOverlay(cancelled: cancelled) {
            onTransitionFinished?()
            onDidEnd?(hostIsAttached)
        }
        if MediaPlaybackFullScreenResumePolicy.shouldResumePlayback(
            cancelled: cancelled,
            isPlayingNow: isPlayingNow,
            hostIsAttached: hostIsAttached
        ) {
            player?.play()
        } else if MediaPlaybackFullScreenResumePolicy.shouldPausePlayback(
            cancelled: cancelled,
            hostIsAttached: hostIsAttached
        ) {
            player?.pause()
        }
    }
}

/// Sidecar captions on an `AVPlayerViewController.contentOverlayView`.
///
/// The player's own clock drives the label: a periodic time observer maps
/// player time → `TimedText.currentCue` → `UILabel`. AVKit detaches the inline
/// host during fullscreen, so captions must not depend on SwiftUI
/// `updateUIViewController`, layout, or any other host callback to advance.
/// Track selection stays here too; it never round-trips through SwiftUI state.
///
/// The overlay is documented for noninteractive content, but the language
/// button lives there because it must follow the video into fullscreen.
@MainActor
final class TimedTextCaptionOverlay {
    static let captionTag = 0x0C4D
    static let languageTag = 0x0C4E
    static let refreshInterval = CMTime(seconds: 0.2, preferredTimescale: 600)

    private let label = UILabel()
    private let languageButton = UIButton(type: .system)
    private var constraints: [NSLayoutConstraint] = []
    private(set) var tracks: [TimedText.Track] = []
    private(set) var selectedIndex = 0
    private weak var observedPlayer: AVPlayer?
    private var timeObserver: Any?

    init() {
        label.tag = Self.captionTag
        label.numberOfLines = 3
        label.textAlignment = .center
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.textColor = .white
        label.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        label.layer.cornerRadius = 8
        label.layer.masksToBounds = true
        label.translatesAutoresizingMaskIntoConstraints = false
        label.isHidden = true

        languageButton.tag = Self.languageTag
        languageButton.accessibilityLabel = "Caption language"
        languageButton.tintColor = .white
        languageButton.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        languageButton.layer.cornerRadius = 18
        languageButton.translatesAutoresizingMaskIntoConstraints = false
        languageButton.setImage(UIImage(systemName: "captions.bubble"), for: .normal)
        languageButton.showsMenuAsPrimaryAction = true
        languageButton.isHidden = true
    }

    isolated deinit {
        removeTimeObserver()
    }

    /// Install the label and language control on `overlay`. Idempotent; a new
    /// overlay (a replacement player controller) takes the views over.
    func attach(to overlay: UIView) {
        guard label.superview !== overlay || languageButton.superview !== overlay else { return }
        NSLayoutConstraint.deactivate(constraints)
        label.removeFromSuperview()
        languageButton.removeFromSuperview()
        overlay.addSubview(label)
        overlay.addSubview(languageButton)
        constraints = [
            label.leadingAnchor.constraint(greaterThanOrEqualTo: overlay.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(lessThanOrEqualTo: overlay.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            label.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            label.bottomAnchor.constraint(equalTo: overlay.safeAreaLayoutGuide.bottomAnchor, constant: -52),
            languageButton.topAnchor.constraint(equalTo: overlay.safeAreaLayoutGuide.topAnchor, constant: 10),
            languageButton.trailingAnchor.constraint(equalTo: overlay.safeAreaLayoutGuide.trailingAnchor, constant: -10),
            languageButton.widthAnchor.constraint(equalToConstant: 36),
            languageButton.heightAnchor.constraint(equalToConstant: 36),
        ]
        NSLayoutConstraint.activate(constraints)
        refresh()
    }

    /// Observe `player`'s clock. The observer on a previous player is removed
    /// here, on replacement or `nil`, never because an inline host detached.
    func setPlayer(_ player: AVPlayer?) {
        guard player !== observedPlayer || (player != nil) != (timeObserver != nil) else { return }
        removeTimeObserver()
        observedPlayer = player
        if let player {
            timeObserver = player.addPeriodicTimeObserver(
                forInterval: Self.refreshInterval,
                queue: .main
            ) { [weak self] time in
                MainActor.assumeIsolated {
                    self?.showCaption(at: time.seconds)
                }
            }
        }
        refresh()
    }

    func setTimedText(_ result: TimedText.LoadResult) {
        tracks = result.tracks
        selectedIndex = result.selectedIndex
        applyLanguageControl()
        refresh()
    }

    func select(_ index: Int) {
        guard tracks.indices.contains(index), index != selectedIndex else { return }
        selectedIndex = index
        applyLanguageControl()
        refresh()
    }

    /// Stop observing and drop captions. Safe to call more than once.
    func dispose() {
        setPlayer(nil)
        setTimedText(.empty)
    }

    private func refresh() {
        showCaption(at: observedPlayer?.currentTime().seconds ?? .nan)
    }

    private func showCaption(at seconds: TimeInterval) {
        let text = tracks.indices.contains(selectedIndex)
            ? TimedText.currentCue(in: tracks[selectedIndex].cues, at: seconds)?.text
            : nil
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let display = trimmed.isEmpty ? nil : "  \(trimmed)  "
        if label.text != display {
            label.text = display
        }
        label.isHidden = display == nil
    }

    private func applyLanguageControl() {
        let showsControl = tracks.count > 1
        languageButton.isHidden = !showsControl
        guard showsControl else {
            languageButton.menu = nil
            return
        }
        languageButton.menu = UIMenu(children: tracks.indices.map { index in
            UIAction(
                title: tracks[index].languageLabel,
                state: index == selectedIndex ? .on : .off
            ) { [weak self] _ in
                self?.select(index)
            }
        })
    }

    private func removeTimeObserver() {
        if let timeObserver, let observedPlayer {
            observedPlayer.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        observedPlayer = nil
    }
}

@MainActor
enum InlineVideoPlayerConfiguration {
    static func apply(to controller: AVPlayerViewController) {
        controller.showsPlaybackControls = true
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.entersFullScreenWhenPlaybackBegins = false
        controller.exitsFullScreenWhenPlaybackEnds = false
        controller.view.accessibilityIdentifier = "videoPlayer.native"
    }
}

final class InlineVideoPlayerDelegate: NSObject, AVPlayerViewControllerDelegate {
    var onFullScreenChange: ((Bool) -> Void)?
    var onFullScreenWillEnd: (() -> Void)?
    var onFullScreenDidEnd: ((Bool) -> Void)?
    var onFullScreenTransitionFinished: (() -> Void)?
    var onPictureInPictureChange: ((Bool) -> Void)?
    var onPictureInPictureDidStop: ((Bool) -> Void)?
    private var wasPlayingBeforeFullScreen = false

    init(
        onFullScreenChange: ((Bool) -> Void)?,
        onFullScreenWillEnd: (() -> Void)?,
        onFullScreenDidEnd: ((Bool) -> Void)?,
        onFullScreenTransitionFinished: (() -> Void)?,
        onPictureInPictureChange: ((Bool) -> Void)?,
        onPictureInPictureDidStop: ((Bool) -> Void)?
    ) {
        self.onFullScreenChange = onFullScreenChange
        self.onFullScreenWillEnd = onFullScreenWillEnd
        self.onFullScreenDidEnd = onFullScreenDidEnd
        self.onFullScreenTransitionFinished = onFullScreenTransitionFinished
        self.onPictureInPictureChange = onPictureInPictureChange
        self.onPictureInPictureDidStop = onPictureInPictureDidStop
    }

    func playerViewController(
        _ playerViewController: AVPlayerViewController,
        willBeginFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator
    ) {
        wasPlayingBeforeFullScreen = MainActor.assumeIsolated {
            playerViewController.player?.timeControlStatus == .playing
                || playerViewController.player?.rate ?? 0 > 0
        }
        onFullScreenChange?(true)
        // AVKit presents it itself, over the window, so over the page's lock too.
        MainActor.assumeIsolated {
            if let fullScreen = coordinator.viewController(forKey: .to) {
                Router.note(fullScreen, from: playerViewController)
            }
        }
        if wasPlayingBeforeFullScreen {
            MainActor.assumeIsolated {
                playerViewController.player?.play()
            }
        }
        // Letting go of a pinch cancels the presentation after this claimed it.
        // Full screen never opened, so hand ownership and the navigation freeze
        // back; AVKit sends no end callbacks for a begin that did not happen.
        // Coordinator completions run on the main thread.
        nonisolated(unsafe) let onFullScreenChange = onFullScreenChange
        MainActor.assumeIsolated {
            _ = coordinator.animate(alongsideTransition: nil) { context in
                guard context.isCancelled else { return }
                MainActor.assumeIsolated { onFullScreenChange?(false) }
            }
        }
#if DEBUG
        MainActor.assumeIsolated {
            AuthenticatedMediaE2EPlaybackProbe.bindPresentedFullscreen(
                from: playerViewController,
                destination: coordinator.viewController(forKey: .to)
            )
            coordinator.animate(alongsideTransition: { context in
                MainActor.assumeIsolated {
                    AuthenticatedMediaE2EPlaybackProbe.bindPresentedFullscreen(
                        from: playerViewController,
                        destination: context.viewController(forKey: .to)
                    )
                }
            }, completion: { context in
                MainActor.assumeIsolated {
                    AuthenticatedMediaE2EPlaybackProbe.bindPresentedFullscreen(
                        from: playerViewController,
                        destination: context.isCancelled ? nil : context.viewController(forKey: .to)
                    )
                }
            })
        }
#endif
    }

    func playerViewController(
        _ playerViewController: AVPlayerViewController,
        willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator
    ) {
        // Keep ownership through the dismiss animation. AVKit still holds
        // the player until this coordinator completes.
        onFullScreenWillEnd?()
        let handoff = FullScreenEndHandoff(
            onDidEnd: onFullScreenDidEnd,
            onTransitionFinished: onFullScreenTransitionFinished
        )
        MainActor.assumeIsolated {
            let isPlayingNow = playerViewController.player?.timeControlStatus == .playing
                || playerViewController.player?.rate ?? 0 > 0
            let player = playerViewController.player
            let animated = coordinator.animate(alongsideTransition: nil) { context in
                let hostIsAttached = playerViewController.view.window != nil
                    || playerViewController.view.superview != nil
                handoff.complete(
                    cancelled: context.isCancelled,
                    player: player,
                    isPlayingNow: isPlayingNow,
                    hostIsAttached: hostIsAttached
                )
            }
            if !animated {
                let hostIsAttached = playerViewController.view.window != nil
                    || playerViewController.view.superview != nil
                handoff.complete(
                    cancelled: false,
                    player: player,
                    isPlayingNow: isPlayingNow,
                    hostIsAttached: hostIsAttached
                )
            }
        }
    }

    func playerViewControllerWillStartPictureInPicture(
        _ playerViewController: AVPlayerViewController
    ) {
        onPictureInPictureChange?(true)
    }

    func playerViewControllerDidStopPictureInPicture(
        _ playerViewController: AVPlayerViewController
    ) {
        let hostIsAttached = MainActor.assumeIsolated {
            playerViewController.view.window != nil
                || playerViewController.view.superview != nil
        }
        onPictureInPictureDidStop?(hostIsAttached)
    }
}

@MainActor
enum SystemVideoPlaybackPresenter {
    static func present(
        source: AuthenticatedMediaSource,
        from presenter: UIViewController,
        telemetrySource: String = "authenticated_media",
        telemetrySessionId: String? = nil,
        startedNs: UInt64? = nil
    ) {
        let controller = AuthenticatedMediaPlayerViewController()
        controller.configure(
            source: source,
            autoplay: false,
            telemetrySource: telemetrySource,
            telemetrySessionId: telemetrySessionId,
            startedNs: startedNs
        )
        if ChatReaderOpenLookup.open(
            .video(
                ChatReaderVideoContent(
                    source: source,
                    telemetrySource: telemetrySource,
                    telemetrySessionId: telemetrySessionId,
                    startedNs: startedNs
                )
            ),
            from: presenter
        ) {
            return
        }
        controller.modalPresentationStyle = .fullScreen
        controller.overrideUserInterfaceStyle = ThemeRuntimeState.currentThemeID().preferredColorScheme == .light ? .light : .dark
        guard Router.note(controller, from: presenter) else { return }
        presenter.present(controller, animated: true) {
            controller.player?.play()
        }
    }
}
