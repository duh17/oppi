import AVFoundation
import UIKit
import UniformTypeIdentifiers

/// Loudness over a file's length, read on the device from the file's own bytes.
///
/// The server cannot decode MP3, AAC or Opus without a codec it does not ship,
/// so the app decodes: AVFoundation reads the downloaded file as 8 kHz mono
/// PCM and each bin keeps its RMS level, scaled so the loudest bin is 1.
enum AudioWaveformAnalyzer {
    static let binCount = 96
    /// The lowest rate AVFoundation converts to; the levels need no more.
    private static let sampleRate = 8_000.0

    enum Failure: Error {
        case noAudio
        case unreadable
    }

    static func levels(of fileURL: URL, binCount: Int = binCount) async throws -> [Float] {
        let asset = AVURLAsset(url: fileURL)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw Failure.noAudio }
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw Failure.unreadable }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        guard reader.canAdd(output) else { throw Failure.unreadable }
        reader.add(output)
        guard reader.startReading() else { throw Failure.unreadable }

        let samplesPerBin = max(1, Int(duration * sampleRate) / binCount)
        var levels = [Float](repeating: 0, count: binCount)
        var bin = 0
        var sumOfSquares: Float = 0
        var counted = 0
        var samples = [Int16]()
        while let buffer = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            samples.removeAll(keepingCapacity: true)
            samples.append(contentsOf: repeatElement(0, count: length / 2))
            let status = samples.withUnsafeMutableBytes { bytes in
                guard let destination = bytes.baseAddress else { return kCMBlockBufferNoErr }
                return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: destination)
            }
            guard status == kCMBlockBufferNoErr else { throw Failure.unreadable }
            for sample in samples {
                let value = Float(sample) / Float(Int16.max)
                sumOfSquares += value * value
                counted += 1
                if counted == samplesPerBin {
                    levels[min(bin, binCount - 1)] = max(levels[min(bin, binCount - 1)], (sumOfSquares / Float(counted)).squareRoot())
                    bin += 1
                    sumOfSquares = 0
                    counted = 0
                }
            }
        }
        if counted > 0, bin < binCount {
            levels[bin] = (sumOfSquares / Float(counted)).squareRoot()
        }
        guard reader.status == .completed else { throw Failure.unreadable }
        let loudest = levels.max() ?? 0
        guard loudest > 0 else { return levels }
        return levels.map { $0 / loudest }
    }
}

/// Waveforms by the audio file's `FileVersion`, so a rewritten file is a new
/// key. A file is downloaded and decoded once per version, and concurrent asks
/// share that work. A card asks with `eagerBytes` when it shows, so scrolling
/// past clips never downloads much, and with `maximumBytes` once its clip is
/// played; a larger file keeps the plain seek line. A file that fails is not
/// retried for a short window.
@MainActor
final class AudioWaveformStore {
    /// Decodes a file's levels; the type is the one its HEAD named, for an address that names none.
    typealias Analyzer = @Sendable (AuthenticatedMediaSource, _ contentType: String?) async throws -> [Float]
    typealias HeadReader = @Sendable (AuthenticatedMediaSource) async throws -> RemoteFileHead

    static let shared = AudioWaveformStore()
    /// About an hour of 64 kbit/s speech or eight minutes of 320 kbit/s music.
    static let maximumBytes: Int64 = 32 * 1024 * 1024
    /// What a card downloads before anyone plays it: a song or a short episode.
    static let eagerBytes: Int64 = 8 * 1024 * 1024
    static let countLimit = 64
    static let failureRetryInterval: TimeInterval = 60

    private var levels: [String: [Float]] = [:]
    private var order: [String] = []
    private var inFlight: [String: Task<[Float]?, Never>] = [:]
    private var failedAt: [String: Date] = [:]
    private let analyze: Analyzer
    private let readHead: HeadReader

    init(
        analyze: @escaping Analyzer = { source, type in try await AudioWaveformStore.downloadAndAnalyze(source, contentType: type) },
        readHead: @escaping HeadReader = { source in try await source.loadFileHead() }
    ) {
        self.analyze = analyze
        self.readHead = readHead
    }

    /// The levels last read for this file, before asking whether it changed.
    func cachedLevels(for source: AuthenticatedMediaSource) -> [Float]? {
        FileVersionIndex.shared.version(for: source.identity).flatMap { levels[$0.cacheKey] }
    }

    /// The file's levels as it is now, or nil when it is over `limit` bytes,
    /// has no version, or cannot be decoded.
    func levels(for source: AuthenticatedMediaSource, upTo limit: Int64) async -> [Float]? {
        guard let head = try? await readHead(source), let version = head.version else { return nil }
        FileVersionIndex.shared.record(version, for: source.identity)
        let key = version.cacheKey
        if let cached = levels[key] { return cached }
        guard let size = head.byteCount, size <= min(limit, Self.maximumBytes) else { return nil }
        if let failed = failedAt[key], Date().timeIntervalSince(failed) < Self.failureRetryInterval { return nil }
        if let running = inFlight[key] { return await running.value }
        let analyze = analyze
        let contentType = head.contentType
        let task = Task { @MainActor [weak self] () -> [Float]? in
            let result = try? await analyze(source, contentType)
            self?.finish(key: key, levels: result)
            return result
        }
        inFlight[key] = task
        return await task.value
    }

    private func finish(key: String, levels result: [Float]?) {
        inFlight[key] = nil
        guard let result else {
            failedAt[key] = Date()
            return
        }
        if levels[key] == nil { order.append(key) }
        levels[key] = result
        while order.count > Self.countLimit {
            levels[order.removeFirst()] = nil
        }
    }

    /// Downloads the file to a temporary file, decodes it, and deletes it. AVFoundation reads a
    /// file's type from its extension: a data source's track (`/data-sources/radio/now.audio`)
    /// takes the one its response's type names.
    nonisolated static func downloadAndAnalyze(
        _ source: AuthenticatedMediaSource,
        contentType: String? = nil
    ) async throws -> [Float] {
        let fileExtension = source.sourceFileExtension
            ?? contentType.flatMap { UTType(mimeType: $0)?.preferredFilenameExtension }
            ?? "audio"
        let file = FileManager.default.temporaryDirectory
            .appending(path: "waveform-\(UUID().uuidString)")
            .appendingPathExtension(fileExtension)
        defer { try? FileManager.default.removeItem(at: file) }
        try await source.downloadFile(to: file, configuration: .ephemeral) { _ in }
        return try await Task.detached(priority: .utility) {
            try await AudioWaveformAnalyzer.levels(of: file)
        }.value
    }
}

/// The inline card's scrubber: the file's waveform, played bars in the
/// foreground colour and the rest dimmed, or a plain line without levels.
/// Dragging or tapping seeks while the clip is this card's playback; VoiceOver
/// adjusts it in steps.
final class AudioWaveformScrubber: UIControl {
    var levels: [Float]? {
        didSet { if levels != oldValue { setNeedsDisplay() } }
    }
    /// Played fraction, 0 to 1; nil while the clip is not playing.
    var progress: Double? {
        didSet { if progress != oldValue, !isTracking { setNeedsDisplay() } }
    }
    var duration: TimeInterval?
    var playedColor: UIColor = .label { didSet { setNeedsDisplay() } }
    var remainingColor: UIColor = .secondaryLabel { didSet { setNeedsDisplay() } }
    /// Seeks to a fraction of the length; nil when the clip cannot seek.
    var onSeek: ((Double) -> Void)? {
        didSet { isUserInteractionEnabled = onSeek != nil }
    }

    private var scrubFraction: Double?
    private static let barWidth: CGFloat = 2.5
    private static let barGap: CGFloat = 2
    /// VoiceOver steps: a twentieth of the length.
    private static let accessibilityStep = 0.05

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        contentMode = .redraw
        isUserInteractionEnabled = false
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        accessibilityLabel = String(localized: "Playback position")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 28)
    }

    override func draw(_ rect: CGRect) {
        let fraction = CGFloat(scrubFraction ?? progress ?? 0)
        let playedEdge = bounds.width * fraction
        guard let levels, !levels.isEmpty else {
            // No levels: a 3 pt line like the voice strip's progress.
            let line = CGRect(x: 0, y: bounds.midY - 1.5, width: bounds.width, height: 3)
            remainingColor.setFill()
            UIBezierPath(roundedRect: line, cornerRadius: 1.5).fill()
            playedColor.setFill()
            UIBezierPath(roundedRect: CGRect(x: 0, y: line.minY, width: playedEdge, height: 3), cornerRadius: 1.5).fill()
            return
        }
        let slot = Self.barWidth + Self.barGap
        let count = max(1, Int((bounds.width + Self.barGap) / slot))
        for index in 0..<count {
            // Each bar takes the loudest bin it covers, so short peaks survive resampling.
            let from = index * levels.count / count
            let to = max(from + 1, (index + 1) * levels.count / count)
            let level = CGFloat(levels[from..<min(to, levels.count)].max() ?? 0)
            let height = max(Self.barWidth, bounds.height * (0.12 + 0.88 * level))
            let x = CGFloat(index) * slot
            let bar = CGRect(x: x, y: bounds.midY - height / 2, width: Self.barWidth, height: height)
            (x + Self.barWidth / 2 <= playedEdge && fraction > 0 ? playedColor : remainingColor).setFill()
            UIBezierPath(roundedRect: bar, cornerRadius: Self.barWidth / 2).fill()
        }
    }

    // MARK: Seeking

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        scrub(to: touch)
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        scrub(to: touch)
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        if let touch { scrub(to: touch) }
        if let scrubFraction { onSeek?(scrubFraction) }
        scrubFraction = nil
        setNeedsDisplay()
    }

    override func cancelTracking(with event: UIEvent?) {
        scrubFraction = nil
        setNeedsDisplay()
    }

    private func scrub(to touch: UITouch) {
        guard bounds.width > 0 else { return }
        scrubFraction = min(max(Double(touch.location(in: self).x / bounds.width), 0), 1)
        setNeedsDisplay()
    }

    // MARK: Accessibility

    override var accessibilityValue: String? {
        get {
            guard let duration else { return nil }
            let elapsed = (progress ?? 0) * duration
            return String(
                localized: "\(AudioPlaybackTimeFormatting.clock(elapsed)) of \(AudioPlaybackTimeFormatting.clock(duration))"
            )
        }
        set {}
    }

    override func accessibilityIncrement() {
        onSeek?(min(1, (progress ?? 0) + Self.accessibilityStep))
    }

    override func accessibilityDecrement() {
        onSeek?(max(0, (progress ?? 0) - Self.accessibilityStep))
    }
}
