import ImageIO
import UIKit

/// A cover an audio surface shows: the file's own, or the one Oppi draws.
struct AudioArtwork {
    enum Origin: String {
        case embedded
        case generated
    }

    let image: UIImage
    /// The cover's dominant colour, for a quiet tint around it.
    let tint: UIColor
    let origin: Origin
}

/// What a surface knows about a file's cover before it has one: where an
/// embedded cover is served (when media info says there is one) and what to
/// draw without it.
struct AudioArtworkRequest {
    /// The audio file; its media-artwork route serves the cover.
    let source: AuthenticatedMediaSource?
    /// Media info named a cover (`MediaInfo.artwork`).
    let embedsArtwork: Bool
    let design: AudioCoverDesign

    /// `info` nil means the headers could not be read: the drawn cover stands in.
    init(label: AudioTrackLabel, info: MediaInfo?, source: AuthenticatedMediaSource?) {
        self.source = source
        embedsArtwork = info?.artwork != nil && source?.artworkURL != nil
        design = AudioCoverDesign(title: label.title, artist: info?.tags?.artist)
    }

    /// Two requests for the same cover: same file, same knowledge, same design.
    func isSameCover(as other: Self?) -> Bool {
        guard let other else { return false }
        return source?.identity == other.source?.identity
            && embedsArtwork == other.embedsArtwork
            && design == other.design
    }
}

/// Covers for every audio surface: embedded covers keyed by the cover's
/// `FileVersion`, revalidated with `If-None-Match` on each ask, and drawn
/// covers keyed by design and theme. Concurrent asks for one cover share one
/// fetch. A cover that cannot be fetched or decoded is drawn instead, so a
/// surface always ends with a cover.
@MainActor
final class AudioArtworkStore {
    typealias Loader = @Sendable (AuthenticatedMediaSource, FileVersion?) async throws -> FileRead

    static let shared = AudioArtworkStore()
    /// Covers are decoded to at most this many pixels a side: the lock screen
    /// and the full-screen player show the largest.
    nonisolated static let maxPixelSize = 1_024
    static let totalCostLimit = 48 * 1024 * 1024

    private let embedded = NSCache<NSString, Entry>()
    private let drawn = NSCache<NSString, Entry>()
    private var inFlight: [String: Task<AudioArtwork?, Never>] = [:]
    private let load: Loader

    private final class Entry {
        let artwork: AudioArtwork
        init(_ artwork: AudioArtwork) { self.artwork = artwork }
    }

    init(load: @escaping Loader = { source, held in try await source.loadArtwork(holding: held) }) {
        self.load = load
        embedded.totalCostLimit = Self.totalCostLimit
        drawn.countLimit = 48
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.embedded.removeAllObjects()
                self?.drawn.removeAllObjects()
            }
        }
    }

    /// The cover to show at once: the embedded cover last fetched for this
    /// file, else the drawn one. Nil while an embedded cover has not been
    /// fetched yet, so the surface shows its placeholder instead of a drawn
    /// cover that is about to be replaced.
    func immediateArtwork(for request: AudioArtworkRequest) -> AudioArtwork? {
        guard request.embedsArtwork else { return generatedArtwork(for: request.design) }
        guard let url = request.source?.artworkURL,
              let version = FileVersionIndex.shared.version(for: url.absoluteString) else { return nil }
        return embedded.object(forKey: version.cacheKey as NSString)?.artwork
    }

    /// The cover as it is now: the embedded one when the file serves it, else drawn.
    func artwork(for request: AudioArtworkRequest) async -> AudioArtwork {
        if request.embedsArtwork, let source = request.source, let fetched = await embeddedArtwork(for: source) {
            return fetched
        }
        return generatedArtwork(for: request.design)
    }

    /// The drawn cover for `design` in the current theme.
    func generatedArtwork(for design: AudioCoverDesign) -> AudioArtwork {
        let palette = ThemeRuntimeState.currentPalette().ui
        let key = AudioCoverRenderer.cacheKey(design: design, palette: palette) as NSString
        if let cached = drawn.object(forKey: key) { return cached.artwork }
        let artwork = AudioArtwork(
            image: AudioCoverRenderer.image(design: design, palette: palette, pixelSide: Self.maxPixelSize),
            tint: AudioCoverRenderer.accent(design.primaryAccent, in: palette),
            origin: .generated
        )
        drawn.setObject(Entry(artwork), forKey: key)
        return artwork
    }

    private func embeddedArtwork(for source: AuthenticatedMediaSource) async -> AudioArtwork? {
        guard let url = source.artworkURL else { return nil }
        let name = url.absoluteString
        if let running = inFlight[name] { return await running.value }
        let load = load
        let task = Task { @MainActor [weak self] () -> AudioArtwork? in
            defer { self?.inFlight[name] = nil }
            return await self?.fetch(source: source, name: name, load: load)
        }
        inFlight[name] = task
        return await task.value
    }

    private func fetch(source: AuthenticatedMediaSource, name: String, load: Loader) async -> AudioArtwork? {
        let held = FileVersionIndex.shared.version(for: name)
        // A held version only helps while its cover is still cached.
        let holding = held.flatMap { embedded.object(forKey: $0.cacheKey as NSString) == nil ? nil : $0 }
        let read: FileRead
        do {
            read = try await load(source, holding)
        } catch FileDownloadError.rejected(let status, _) where status == 404 {
            FileVersionIndex.shared.record(nil, for: name)
            return nil
        } catch {
            // Unreachable: the cover last fetched, if any, still stands.
            return holding.flatMap { embedded.object(forKey: $0.cacheKey as NSString)?.artwork }
        }
        switch read {
        case .notModified(let version):
            return embedded.object(forKey: version.cacheKey as NSString)?.artwork
        case .modified(let data, let version):
            FileVersionIndex.shared.record(version, for: name)
            guard let decoded = await Self.decode(data) else { return nil }
            let artwork = AudioArtwork(image: decoded.image, tint: decoded.tint, origin: .embedded)
            if let version {
                embedded.setObject(Entry(artwork), forKey: version.cacheKey as NSString, cost: decoded.cost)
            }
            return artwork
        }
    }

    /// Downsampled off the main actor; a corrupt image is no cover.
    nonisolated private static func decode(_ data: Data) async -> (image: UIImage, tint: UIColor, cost: Int)? {
        await Task.detached(priority: .utility) {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, options),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceShouldCacheImmediately: true,
                      kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                  ] as CFDictionary) else { return nil }
            let tint = AudioCoverRenderer.dominantColor(of: image) ?? .gray
            return (UIImage(cgImage: image), tint, image.bytesPerRow * image.height)
        }.value
    }
}

/// Draws `AudioCoverDesign` in the theme's colours: a deep base, soft glows of
/// two accents, a waveform motif along the bottom, and the title's initial.
enum AudioCoverRenderer {
    static func accent(_ index: Int, in palette: ThemeUIKitPalette) -> UIColor {
        let accents = [palette.blue, palette.purple, palette.cyan, palette.green, palette.orange, palette.red, palette.yellow]
        return accents[((index % accents.count) + accents.count) % accents.count]
    }

    static func cacheKey(design: AudioCoverDesign, palette: ThemeUIKitPalette) -> String {
        let colors = [accent(design.primaryAccent, in: palette), accent(design.secondaryAccent, in: palette), palette.bgDark]
            .map { $0.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)).hexKey }
        return "\(design.hashValue)|\(design.initial)|\(colors.joined(separator: ","))"
    }

    static func image(design: AudioCoverDesign, palette: ThemeUIKitPalette, pixelSide: Int) -> UIImage {
        let side = CGFloat(pixelSide)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let primary = accent(design.primaryAccent, in: palette)
        let secondary = accent(design.secondaryAccent, in: palette)
        let base = palette.bgDark.blended(with: primary, fraction: 0.28)
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            let cg = context.cgContext
            let space = CGColorSpaceCreateDeviceRGB()
            base.setFill()
            cg.fill(CGRect(x: 0, y: 0, width: side, height: side))

            // A diagonal wash of the primary accent, then the glows over it.
            let dx = cos(design.angle) * side / 2
            let dy = sin(design.angle) * side / 2
            let center = CGPoint(x: side / 2, y: side / 2)
            if let wash = CGGradient(colorsSpace: space, colors: [
                primary.withAlphaComponent(0.55).cgColor, secondary.withAlphaComponent(0.25).cgColor,
            ] as CFArray, locations: [0, 1]) {
                cg.drawLinearGradient(
                    wash,
                    start: CGPoint(x: center.x - dx, y: center.y - dy),
                    end: CGPoint(x: center.x + dx, y: center.y + dy),
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                )
            }
            for glow in design.glows {
                let color = glow.accent == 0 ? primary : secondary
                guard let gradient = CGGradient(colorsSpace: space, colors: [
                    color.withAlphaComponent(0.85).cgColor, color.withAlphaComponent(0).cgColor,
                ] as CFArray, locations: [0, 1]) else { continue }
                let point = CGPoint(x: glow.x * side, y: glow.y * side)
                cg.drawRadialGradient(
                    gradient, startCenter: point, startRadius: 0,
                    endCenter: point, endRadius: glow.radius * side, options: []
                )
            }
            // Shade toward the bottom so the waveform and initial read on any accent.
            if let shade = CGGradient(colorsSpace: space, colors: [
                UIColor.black.withAlphaComponent(0).cgColor, UIColor.black.withAlphaComponent(0.38).cgColor,
            ] as CFArray, locations: [0, 1]) {
                cg.drawLinearGradient(shade, start: CGPoint(x: 0, y: side * 0.35), end: CGPoint(x: 0, y: side), options: [])
            }

            // The waveform motif: rounded bars along the bottom fifth.
            let inset = side * 0.1
            let barSlot = (side - inset * 2) / CGFloat(design.bars.count)
            let barWidth = barSlot * 0.5
            let baseline = side * 0.88
            let maxHeight = side * 0.2
            UIColor.white.withAlphaComponent(0.32).setFill()
            for (index, level) in design.bars.enumerated() {
                let height = max(barWidth, maxHeight * level)
                let rect = CGRect(
                    x: inset + CGFloat(index) * barSlot + (barSlot - barWidth) / 2,
                    y: baseline - height,
                    width: barWidth,
                    height: height
                )
                UIBezierPath(roundedRect: rect, cornerRadius: barWidth / 2).fill()
            }

            // The initial, top-leading, like a monogram.
            // Small enough that a card's centred play disc leaves it clear.
            let font = UIFont.systemFont(ofSize: side * 0.28, weight: .bold).rounded
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor.white.withAlphaComponent(0.92),
            ]
            (design.initial as NSString).draw(at: CGPoint(x: inset, y: inset * 0.6), withAttributes: attributes)
        }
    }

    /// The most vivid of the image's averaged colours: a 12×12 downsample,
    /// weighted toward saturated, bright pixels so a cover's accent wins over
    /// its dark background.
    static func dominantColor(of image: CGImage) -> UIColor? {
        let side = 12
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return nil }
        var red = 0.0, green = 0.0, blue = 0.0, total = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let r = Double(pixels[index]) / 255, g = Double(pixels[index + 1]) / 255, b = Double(pixels[index + 2]) / 255
            let high = max(r, g, b), low = min(r, g, b)
            let saturation = high > 0 ? (high - low) / high : 0
            let weight = 0.05 + saturation * high
            red += r * weight
            green += g * weight
            blue += b * weight
            total += weight
        }
        guard total > 0 else { return nil }
        return UIColor(red: red / total, green: green / total, blue: blue / total, alpha: 1)
    }
}

/// A square cover with continuous corners. Before a cover is known it shows a
/// quiet placeholder (a note on the theme's highlight), never a spinner.
final class AudioArtworkView: UIView {
    private let imageView = UIImageView()
    private let placeholder = UIImageView()
    private var request: AudioArtworkRequest?
    private var unavailable = false
    private var loadTask: Task<Void, Never>?
    /// The cover shown; nil while the placeholder is up.
    private(set) var artwork: AudioArtwork?
    /// Called when a cover replaces the placeholder or another cover.
    var onArtwork: ((AudioArtwork) -> Void)?

    init(cornerRadius: CGFloat) {
        super.init(frame: .zero)
        layer.cornerRadius = cornerRadius
        layer.cornerCurve = .continuous
        clipsToBounds = true
        isAccessibilityElement = false
        imageView.contentMode = .scaleAspectFill
        placeholder.contentMode = .center
        for view in [placeholder, imageView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: leadingAnchor),
                view.trailingAnchor.constraint(equalTo: trailingAnchor),
                view.topAnchor.constraint(equalTo: topAnchor),
                view.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        applyPalette()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit { loadTask?.cancel() }

    /// `request` nil: the file's headers are still being read. `unavailable`:
    /// the file cannot be played, so no cover is fetched.
    func apply(_ request: AudioArtworkRequest?, unavailable: Bool = false) {
        let changed = unavailable != self.unavailable
            || !(request?.isSameCover(as: self.request) ?? (self.request == nil))
        self.unavailable = unavailable
        applyPalette()
        if changed {
            loadTask?.cancel()
            loadTask = nil
            self.request = request
            show(nil, animated: false)
        } else if artwork != nil || loadTask != nil {
            return
        }
        guard let request, !unavailable else { return }
        let store = AudioArtworkStore.shared
        if let immediate = store.immediateArtwork(for: request) {
            show(immediate, animated: false)
            // An embedded cover is still revalidated: the file may have a new one.
            guard request.embedsArtwork else { return }
        }
        loadTask = Task { [weak self] in
            let artwork = await store.artwork(for: request)
            guard let self, !Task.isCancelled, request.isSameCover(as: self.request) else { return }
            self.loadTask = nil
            if self.artwork?.image !== artwork.image { self.show(artwork, animated: window != nil) }
        }
    }

    private func applyPalette() {
        let palette = ThemeRuntimeState.currentPalette().ui
        backgroundColor = palette.bgHighlight
        placeholder.tintColor = palette.comment.withAlphaComponent(0.7)
        placeholder.image = UIImage(
            systemName: unavailable ? "speaker.slash.fill" : "music.note",
            withConfiguration: UIImage.SymbolConfiguration(textStyle: .title3)
        )
    }

    private func show(_ artwork: AudioArtwork?, animated: Bool) {
        self.artwork = artwork
        let apply = {
            self.imageView.image = artwork?.image
            self.imageView.alpha = artwork == nil ? 0 : 1
            self.placeholder.alpha = artwork == nil ? 1 : 0
        }
        if animated {
            UIView.transition(with: self, duration: 0.25, options: [.transitionCrossDissolve, .allowUserInteraction], animations: apply)
        } else {
            apply()
        }
        if let artwork { onArtwork?(artwork) }
    }
}

private extension UIColor {
    func blended(with other: UIColor, fraction: CGFloat) -> UIColor {
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
        other.getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
        return UIColor(
            red: r1 + (r2 - r1) * fraction,
            green: g1 + (g2 - g1) * fraction,
            blue: b1 + (b2 - b1) * fraction,
            alpha: 1
        )
    }

    var hexKey: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "%02x%02x%02x", Int(r * 255), Int(g * 255), Int(b * 255))
    }
}

private extension UIFont {
    var rounded: UIFont {
        fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: pointSize) } ?? self
    }
}
