import AVFoundation
import UIKit

/// Where an inline video's pre-tap still frame comes from.
///
/// The frame is read through the same bearer-authenticated resource loader the
/// player uses, so no token enters a URL and no new auth path exists. The
/// generator builds an `AVURLAsset` only; no `AVPlayer` or playback session is
/// created until the user taps play.
enum InlineVideoStillFrameGenerator {
    /// Fraction of a short clip to sample; frame zero is often black.
    fileprivate static let sampleTimeLimitSeconds = 1.0

    /// Returns the frame, or nil when it cannot be read. A stalled server is
    /// bounded by the loader's URLSession request timeout, which fails the
    /// loading request so `load` and `image(at:)` return.
    static func generate(source: AuthenticatedMediaSource, maxPixelSize: CGSize) async -> UIImage? {
        await reading(source) { asset in
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = maxPixelSize
            generator.requestedTimeToleranceBefore = .positiveInfinity
            generator.requestedTimeToleranceAfter = .positiveInfinity

            let seconds = await length(of: asset).map { min(sampleTimeLimitSeconds, $0 / 10) } ?? 0
            return (try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)))
                .map { UIImage(cgImage: $0.image) }
        }
    }

    /// How long the video is, in seconds; nil when that cannot be read.
    static func length(of source: AuthenticatedMediaSource) async -> TimeInterval? {
        await reading(source) { await length(of: $0) }
    }

    private static func length(of asset: AVURLAsset) async -> TimeInterval? {
        guard let seconds = try? await asset.load(.duration).seconds, seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    private static func reading<Found: Sendable>(
        _ source: AuthenticatedMediaSource, _ work: (AVURLAsset) async -> Found
    ) async -> Found {
        let loader = AuthenticatedMediaResourceLoader(source: source)
        let asset = AVURLAsset(url: AuthenticatedMediaPlaybackSession.makeAssetURL())
        asset.resourceLoader.setDelegate(loader, queue: loader.delegateQueue)
        let found = await work(asset)

        // AVAssetResourceLoader does not retain its delegate. Detach it, then drain
        // the delegate queue while the loader is still retained so a queued
        // `didCancel` never runs against a released loader.
        asset.resourceLoader.setDelegate(nil, queue: nil)
        await withCheckedContinuation { continuation in
            loader.delegateQueue.async { continuation.resume() }
        }
        withExtendedLifetime(loader) {}
        return found
    }
}

/// Memory-bounded still-frame owner keyed by the video's `FileVersion` and
/// target size.
///
/// A row that scrolls back in finds its frame here instead of re-decoding.
/// Each request asks the server for the video's version first (a `HEAD`
/// holding the version last seen, so an unchanged file answers `304`), so a
/// re-recorded video is a new key and never shows the old frame. Concurrent
/// requests for one key share one generation, and a waiter that goes away
/// (row recycled) never cancels the shared work, so the result still lands in
/// the cache. A failed key is not retried for a short window so a broken file
/// does not regenerate on every scroll-in.
@MainActor
final class InlineVideoStillFrameStore {
    typealias Generator = @Sendable (AuthenticatedMediaSource, CGSize) async -> UIImage?
    /// The source's current version, holding the one last seen. Nil when the
    /// server names none; throws when it cannot be asked.
    typealias VersionReader = @Sendable (AuthenticatedMediaSource, FileVersion?) async throws -> FileVersion?

    static let countLimit = 48
    static let totalCostLimit = 48 * 1024 * 1024
    static let failureRetryInterval: TimeInterval = 30

    private(set) static var shared = InlineVideoStillFrameStore()

    private let cache = NSCache<NSString, UIImage>()
    /// What the cache was given since its last removal. `NSCache` reports
    /// neither its entry count nor its cost, so `removeAll()` reports these.
    private var footprint = CacheFootprint()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    private var failedAt: [String: Date] = [:]
    /// Bumped by `removeAll()`. A generation that started before the bump never
    /// writes its result back, so a memory warning cannot be undone by work in flight.
    private var epoch = 0
    private let generator: Generator
    private let readVersion: VersionReader
    #if DEBUG
    private(set) var debugGenerationCountForTesting = 0
    #endif

    init(
        generator: @escaping Generator = { source, size in
            await InlineVideoStillFrameGenerator.generate(source: source, maxPixelSize: size)
        },
        readVersion: @escaping VersionReader = { source, held in
            try await source.loadFileHead(holding: held).version
        },
        notificationCenter: NotificationCenter = .default
    ) {
        self.generator = generator
        self.readVersion = readVersion
        cache.countLimit = Self.countLimit
        cache.totalCostLimit = Self.totalCostLimit
        // The shared store lives for the process. Test stores leave a weak-self
        // observer behind, which is inert once the store is gone.
        notificationCenter.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.removeAll() }
        }
    }

    private static func key(_ version: FileVersion, _ size: CGSize) -> String {
        "\(version.cacheKey)|\(Int(size.width))x\(Int(size.height))"
    }

    /// The frame cached for this version of the video, if any.
    func cachedImage(for version: FileVersion, maxPixelSize: CGSize) -> UIImage? {
        cache.object(forKey: Self.key(version, maxPixelSize) as NSString)
    }

    /// The frame last cached for `source`, before asking whether it changed.
    func lastImage(for source: AuthenticatedMediaSource, maxPixelSize: CGSize) -> UIImage? {
        FileVersionIndex.shared.version(for: source.identity).flatMap { cachedImage(for: $0, maxPixelSize: maxPixelSize) }
    }

    /// The frame of the video as it is now. A video that cannot be asked about
    /// keeps the frame last cached; one the server says is gone has none; one
    /// with no version is generated and not cached.
    func image(for source: AuthenticatedMediaSource, maxPixelSize: CGSize) async -> UIImage? {
        let name = source.identity
        let held = FileVersionIndex.shared.version(for: name)
        let current: FileVersion?
        do {
            current = try await readVersion(source, held)
        } catch FileDownloadError.rejected(let status, _) where status == 404 {
            FileVersionIndex.shared.record(nil, for: name)
            return nil
        } catch {
            return lastImage(for: source, maxPixelSize: maxPixelSize)
        }
        FileVersionIndex.shared.record(current, for: name)
        guard let current else { return await generator(source, maxPixelSize) }
        return await image(for: source, version: current, maxPixelSize: maxPixelSize)
    }

    private func image(for source: AuthenticatedMediaSource, version: FileVersion, maxPixelSize: CGSize) async -> UIImage? {
        let key = Self.key(version, maxPixelSize)
        if let cached = cache.object(forKey: key as NSString) { return cached }
        if let failed = failedAt[key], Date().timeIntervalSince(failed) < Self.failureRetryInterval {
            return nil
        }

        let task: Task<UIImage?, Never>
        if let running = inFlight[key] {
            task = running
        } else {
            #if DEBUG
            debugGenerationCountForTesting += 1
            #endif
            let generator = generator
            let startEpoch = epoch
            // Completion runs inside the shared task so the cache is populated
            // before any waiter resumes.
            task = Task { @MainActor [weak self] in
                let image = await generator(source, maxPixelSize)
                self?.finish(key: key, image: image, epoch: startEpoch)
                return image
            }
            inFlight[key] = task
        }
        return await task.value
    }

    private func finish(key: String, image: UIImage?, epoch startEpoch: Int) {
        guard startEpoch == epoch else { return }
        inFlight[key] = nil
        guard let image else {
            failedAt[key] = Date()
            return
        }
        failedAt[key] = nil
        let cost = max(1, Int(image.size.width * image.scale) * Int(image.size.height * image.scale) * 4)
        // `image(for:)` answers a cached frame before it generates, so a second
        // insert of one key is not new memory: only a cold insert grows the tally.
        if cache.object(forKey: key as NSString) == nil {
            footprint.record(cost, limit: Self.totalCostLimit)
        }
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }

    /// Drops every frame and reports what the cache was holding.
    @discardableResult
    func removeAll() -> CacheFootprint {
        let freed = footprint.capped(
            entries: Self.countLimit,
            bytes: Self.totalCostLimit
        )
        footprint = CacheFootprint()
        epoch += 1
        // In-flight generations keep running; the epoch guard discards their results.
        inFlight.removeAll()
        cache.removeAllObjects()
        failedAt.removeAll()
        return freed
    }

    #if DEBUG
    static func installForTesting(_ store: InlineVideoStillFrameStore) { shared = store }
    #endif
}
