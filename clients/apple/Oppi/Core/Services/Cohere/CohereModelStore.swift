import CohereKit
import Foundation
import Network
import OSLog
import Synchronization
import UIKit

private let cohereStoreLogger = Logger(
    subsystem: AppIdentifiers.subsystem,
    category: "CohereModelStore"
)

/// Persistent resume metadata stored beside `resume.data` so an interrupted
/// download can display how many bytes were kept and resume the right file.
private struct CohereResumeMetadata: Codable, Sendable {
    let fileName: String
    let keptBytes: Int64
}

/// Manages downloading, verifying, converting, and deleting on-device Cohere dictation models.
@MainActor @Observable
final class CohereModelStore {
    enum State: Hashable, Equatable, Sendable {
        case notDownloaded
        case downloading(progress: Double, downloadedBytes: Int64, totalBytes: Int64)
        case downloaded
        case converting(progress: Double)
        case ready(bytes: Int64)
        case failed(reason: String, resumable: Bool, keptBytes: Int64)
        case unsupported(reason: String)

        var isReady: Bool {
            if case .ready = self { return true }
            return false
        }

        var isUnsupported: Bool {
            if case .unsupported = self { return true }
            return false
        }
    }

    /// Tri-state hardware support status so callers distinguish an in-flight
    /// background probe (`.unknown`) from a confirmed unsupported device.
    enum DeviceSupport: Hashable, Sendable {
        case unknown
        case supported
        case unsupported
    }

    static let shared = CohereModelStore()

    static let unsupportedReasonText =
        "On-device Cohere needs a newer device with more memory."

    nonisolated private static let readyMarkerFileName = CohereConverter.readyMarkerFileName
    private static let stagingDirectoryName = "staging"
    private static let resumeDataFileName = "resume.data"
    private static let resumeMetadataFileName = "resume-meta.json"

    typealias BackgroundTaskBeginner = @MainActor (
        _ name: String,
        _ expirationHandler: @escaping @Sendable () -> Void
    ) -> UIBackgroundTaskIdentifier
    typealias BackgroundTaskEnder = @Sendable (UIBackgroundTaskIdentifier) -> Void

    private final class AtomicFlag: Sendable {
        private let storage = Mutex(false)
        var isSet: Bool { storage.withLock { $0 } }
        func set() { storage.withLock { $0 = true } }
    }

    private final class BackgroundTaskToken: @unchecked Sendable {
        private let lock = Mutex<UIBackgroundTaskIdentifier>(.invalid)
        private let endHandler: BackgroundTaskEnder

        init(endHandler: @escaping BackgroundTaskEnder) {
            self.endHandler = endHandler
        }

        func set(_ id: UIBackgroundTaskIdentifier) {
            lock.withLock { $0 = id }
        }

        func endIfNeeded() {
            let id = lock.withLock { current -> UIBackgroundTaskIdentifier in
                let value = current
                current = .invalid
                return value
            }
            guard id != .invalid else { return }
            endHandler(id)
        }
    }

    let spec: CohereModelSpec
    let storageDirectory: URL

    private(set) var state: State = .notDownloaded
    private var hardwareSupport: Bool?

    /// Hook invoked before deleting a ready model so the provider unloads resident GPU weights.
    @ObservationIgnored var onWillDeleteModel: (@MainActor () -> Void)?

    @ObservationIgnored private let factory: CohereEngineFactory
    @ObservationIgnored private let downloader: any CohereModelDownloading
    @ObservationIgnored private let availableDiskSpace: @Sendable () -> Int64?
    @ObservationIgnored private let checkExpensiveNetwork: @Sendable () async -> Bool
    @ObservationIgnored private let isAppForeground: @MainActor () -> Bool
    @ObservationIgnored private let isPlatformEnabled: Bool
    @ObservationIgnored private let beginBackgroundTaskHandler: BackgroundTaskBeginner
    @ObservationIgnored private let endBackgroundTaskHandler: BackgroundTaskEnder
    @ObservationIgnored private let isPreviewFixed: Bool

    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var activeTaskKey: String?
    @ObservationIgnored private var activeConversionCancelFlag: AtomicFlag?
    @ObservationIgnored private var conversionGeneration = 0
    @ObservationIgnored private var supportProbeTask: Task<Bool, Never>?
    @ObservationIgnored private var inMemoryResumeData: Data?
    @ObservationIgnored private var inMemoryResumeFileName: String?

    init(
        spec: CohereModelSpec = .nano,
        factory: CohereEngineFactory = .live,
        downloader: any CohereModelDownloading = BackgroundCohereModelDownloader.shared,
        storageDirectory: URL? = nil,
        availableDiskSpace: @escaping @Sendable () -> Int64? = { CohereModelStore.defaultAvailableDiskSpace() },
        isExpensiveNetwork: @escaping @Sendable () async -> Bool = { await CohereModelStore.probeExpensiveNetwork() },
        isAppForeground: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState != .background },
        isPlatformEnabled: Bool = PlatformCapabilities.cohereDictation,
        beginBackgroundTask: @escaping BackgroundTaskBeginner = { name, onExpire in
            guard PlatformCapabilities.suspendsInBackground else { return .invalid }
            return UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: onExpire)
        },
        endBackgroundTask: BackgroundTaskEnder? = nil
    ) {
        self.spec = spec
        self.factory = factory
        self.downloader = downloader
        self.storageDirectory = storageDirectory ?? spec.defaultStorageDirectory()
        self.availableDiskSpace = availableDiskSpace
        self.checkExpensiveNetwork = isExpensiveNetwork
        self.isAppForeground = isAppForeground
        self.isPlatformEnabled = isPlatformEnabled
        self.beginBackgroundTaskHandler = beginBackgroundTask
        if let endBackgroundTask {
            self.endBackgroundTaskHandler = endBackgroundTask
        } else {
            // The token can end the task off the main actor; UIKit documents
            // endBackgroundTask(_:) as safe to call from any thread.
            let application = UIApplication.shared
            self.endBackgroundTaskHandler = { id in application.endBackgroundTask(id) }
        }
        self.isPreviewFixed = false
        restoreStateFromDisk()
    }

    /// Fixed-state store for previews and UI screenshot captures.
    private init(previewState: State, spec: CohereModelSpec) {
        self.spec = spec
        self.factory = .live
        self.downloader = BackgroundCohereModelDownloader.shared
        self.storageDirectory = spec.defaultStorageDirectory()
        self.availableDiskSpace = { nil }
        self.checkExpensiveNetwork = { false }
        self.isAppForeground = { true }
        self.isPlatformEnabled = true
        self.beginBackgroundTaskHandler = { _, _ in .invalid }
        self.endBackgroundTaskHandler = { _ in }
        self.isPreviewFixed = true
        self.hardwareSupport = !previewState.isUnsupported
        self.state = previewState
    }

    #if DEBUG
    static func preview(state: State, spec: CohereModelSpec = .nano) -> CohereModelStore {
        CohereModelStore(previewState: state, spec: spec)
    }
    #endif

    // MARK: - Queries

    var deviceSupport: DeviceSupport {
        if isPreviewFixed {
            return state.isUnsupported ? .unsupported : .supported
        }
        guard isPlatformEnabled else { return .unsupported }
        if state.isUnsupported { return .unsupported }
        switch hardwareSupport {
        case .none:
            return .unknown
        case .some(true):
            return .supported
        case .some(false):
            return .unsupported
        }
    }

    var isNanoReady: Bool {
        state.isReady
    }

    var readyModelDirectory: URL? {
        state.isReady ? storageDirectory : nil
    }

    func isOnExpensiveNetwork() async -> Bool {
        await checkExpensiveNetwork()
    }

    // MARK: - Actions

    /// Starts downloading or resumes an interrupted download, then converts if in foreground.
    func startDownload() {
        guard !isPreviewFixed else { return }
        guard isPlatformEnabled, !state.isUnsupported else { return }
        switch state {
        case .downloading, .converting, .ready, .unsupported:
            return
        case .downloaded:
            startConversionIfNeeded()
            return
        case .notDownloaded, .failed:
            break
        }

        if hardwareSupport == nil {
            guard activeTask == nil else { return }
            activeTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let supported = await self.resolveDeviceSupportIfNeeded()
                guard supported, !Task.isCancelled else {
                    self.activeTask = nil
                    return
                }
                await self.startDownloadAfterSupportCheck()
            }
            return
        }

        guard hardwareSupport == true else { return }

        // If all raw files are already staged (e.g. a previous conversion failed),
        // resume conversion instead of re-downloading.
        if allStagedFilesExist() {
            state = .downloaded
            startConversionIfNeeded()
            return
        }

        if let freeSpace = availableDiskSpace(), freeSpace < spec.requiredFreeSpaceBytes {
            let needed = Self.formattedSize(spec.requiredFreeSpaceBytes)
            state = .failed(
                reason: "Not enough storage space. Free at least \(needed) and try again.",
                resumable: false,
                keptBytes: 0
            )
            recordModelTelemetry(phase: .download, status: .error, errorKind: .insufficientSpace)
            return
        }

        activeTask?.cancel()
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runDownloadPipeline()
        }
    }

    private func startDownloadAfterSupportCheck() async {
        if allStagedFilesExist() {
            state = .downloaded
            if isAppForeground() {
                await runConversionPipeline()
            } else {
                activeTask = nil
            }
            return
        }

        if let freeSpace = availableDiskSpace(), freeSpace < spec.requiredFreeSpaceBytes {
            let needed = Self.formattedSize(spec.requiredFreeSpaceBytes)
            state = .failed(
                reason: "Not enough storage space. Free at least \(needed) and try again.",
                resumable: false,
                keptBytes: 0
            )
            recordModelTelemetry(phase: .download, status: .error, errorKind: .insufficientSpace)
            activeTask = nil
            return
        }

        await runDownloadPipeline()
    }

    /// Triggers conversion when the app returns to foreground with `.downloaded` state.
    func startConversionIfNeeded() {
        guard !isPreviewFixed else { return }
        guard isPlatformEnabled, !state.isUnsupported else { return }
        guard state == .downloaded, activeTask == nil else { return }
        guard isAppForeground() else { return }
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let supported = await self.resolveDeviceSupportIfNeeded()
            guard supported, !Task.isCancelled else {
                self.activeTask = nil
                return
            }
            await self.runConversionPipeline()
        }
    }

    /// Cancels an active download or conversion and discards partial artifacts.
    func cancel() {
        guard !isPreviewFixed else { return }
        let wasConverting: Bool
        switch state {
        case .downloading:
            wasConverting = false
        case .converting, .downloaded:
            wasConverting = true
        default:
            return
        }

        conversionGeneration &+= 1
        activeConversionCancelFlag?.set()
        activeConversionCancelFlag = nil

        if let key = activeTaskKey {
            downloader.cancel(taskKey: key)
            activeTaskKey = nil
        }
        activeTask?.cancel()
        activeTask = nil
        clearAllPartialOutputs()
        state = .notDownloaded
        recordModelTelemetry(
            phase: wasConverting ? .convert : .download,
            status: .cancelled
        )
    }

    /// Deletes the downloaded/converted model from disk and frees its space.
    func deleteModel() {
        guard !isPreviewFixed else { return }
        conversionGeneration &+= 1
        activeConversionCancelFlag?.set()
        activeConversionCancelFlag = nil
        if let key = activeTaskKey {
            downloader.cancel(taskKey: key)
            activeTaskKey = nil
        }
        activeTask?.cancel()
        activeTask = nil
        onWillDeleteModel?()

        let freedBytes = Self.directorySize(at: storageDirectory)
        inMemoryResumeData = nil
        inMemoryResumeFileName = nil
        // The marker goes first: a kill mid-delete must never leave a Ready model without weights.
        try? FileManager.default.removeItem(at: readyMarkerURL)
        try? FileManager.default.removeItem(at: storageDirectory)
        try? FileManager.default.removeItem(at: converterPartialDirectory)

        if deviceSupport != .unsupported {
            state = .notDownloaded
        }
        recordModelTelemetry(
            phase: .delete,
            status: .ok,
            modelBytes: freedBytes > 0 ? Int(freedBytes) : nil
        )
    }

    /// Re-inspects disk state (e.g. after background URLSession events finish).
    func refreshFromDisk() {
        guard !isPreviewFixed, activeTask == nil else { return }
        restoreStateFromDisk()
    }

    // MARK: - Download Pipeline

    private func runDownloadPipeline() async {
        let start = ContinuousClock.now
        let totalBytes = spec.totalDownloadBytes

        do {
            try ensureStorageDirectoryExcludedFromBackup()
            try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        } catch {
            state = .failed(
                reason: "Couldn\u{2019}t prepare model storage. Try again.",
                resumable: false,
                keptBytes: 0
            )
            recordModelTelemetry(
                phase: .download,
                status: .error,
                durationMs: start.elapsedMs(),
                errorKind: .other
            )
            activeTask = nil
            return
        }

        var completedBytes: Int64 = 0
        for file in spec.files {
            let finalPath = stagingDirectory.appendingPathComponent(file.name)
            if FileManager.default.fileExists(atPath: finalPath.path) {
                completedBytes += file.expectedBytes
            }
        }
        let initialProgress = totalBytes > 0 ? Double(completedBytes) / Double(totalBytes) : 0
        state = .downloading(
            progress: min(1.0, max(0.0, initialProgress)),
            downloadedBytes: completedBytes,
            totalBytes: totalBytes
        )

        for file in spec.files {
            if Task.isCancelled {
                activeTask = nil
                return
            }

            let finalStagedURL = stagingDirectory.appendingPathComponent(file.name)
            if FileManager.default.fileExists(atPath: finalStagedURL.path) {
                let alreadyValid = (try? await verifyFileOffMainActor(url: finalStagedURL, checksum: file.checksum)) ?? false
                if alreadyValid {
                    continue
                }
                // Stale/corrupted staged file: remove and re-download.
                try? FileManager.default.removeItem(at: finalStagedURL)
                completedBytes = max(0, completedBytes - file.expectedBytes)
            }

            let partURL = stagingDirectory.appendingPathComponent("\(file.name).part")
            let taskKey = "\(spec.id)/\(spec.revision)/\(file.name)"
            activeTaskKey = taskKey

            let savedResume = loadResumeData(for: file.name)
            let baseCompleted = completedBytes

            do {
                let downloadedURL = try await downloadWithResumeFallback(
                    file: file,
                    resumeData: savedResume,
                    taskKey: taskKey,
                    destinationURL: partURL,
                    baseCompletedBytes: baseCompleted,
                    totalBytes: totalBytes
                )

                if Task.isCancelled {
                    activeTask = nil
                    activeTaskKey = nil
                    return
                }

                let verified = try await verifyFileOffMainActor(url: downloadedURL, checksum: file.checksum)
                guard verified else {
                    try? FileManager.default.removeItem(at: downloadedURL)
                    clearResumeData()
                    let message = "Download couldn\u{2019}t be verified. Try again."
                    state = .failed(reason: message, resumable: false, keptBytes: 0)
                    recordModelTelemetry(
                        phase: .download,
                        status: .error,
                        durationMs: start.elapsedMs(),
                        errorKind: .checksumMismatch
                    )
                    activeTask = nil
                    activeTaskKey = nil
                    return
                }

                if FileManager.default.fileExists(atPath: finalStagedURL.path) {
                    try FileManager.default.removeItem(at: finalStagedURL)
                }
                try FileManager.default.moveItem(at: downloadedURL, to: finalStagedURL)
                clearResumeData()

                completedBytes += file.expectedBytes
                let fraction = totalBytes > 0 ? Double(completedBytes) / Double(totalBytes) : 1.0
                state = .downloading(
                    progress: min(1.0, max(0.0, fraction)),
                    downloadedBytes: completedBytes,
                    totalBytes: totalBytes
                )
            } catch is CancellationError {
                activeTask = nil
                activeTaskKey = nil
                return
            } catch let failure as CohereDownloadFailure {
                activeTask = nil
                activeTaskKey = nil
                switch failure {
                case .cancelled:
                    return
                case .network(_, _, let resumeData, let keptBytes):
                    let existingMeta = loadResumeMetadata()
                    let existingHasResume = loadResumeData(for: file.name) != nil
                    let previousForFile: Int64 = if existingMeta?.fileName == file.name {
                        max(0, (existingMeta?.keptBytes ?? 0) - baseCompleted)
                    } else {
                        0
                    }
                    let effectiveKeptForFile = keptBytes > 0 ? keptBytes : previousForFile
                    let totalKept = baseCompleted + effectiveKeptForFile
                    let hasNewResume = resumeData != nil && !(resumeData?.isEmpty ?? true)
                    if let resumeData, hasNewResume {
                        saveResumeData(resumeData, fileName: file.name, keptBytes: totalKept)
                    } else if !existingHasResume, baseCompleted > 0 {
                        // Already-verified files stay in staging so retry skips them.
                        saveResumeMetadataOnly(fileName: file.name, keptBytes: baseCompleted)
                    }
                    state = .failed(
                        reason: Self.userFacingDownloadErrorMessage(for: failure, keptBytes: totalKept),
                        resumable: hasNewResume || existingHasResume || baseCompleted > 0,
                        keptBytes: totalKept
                    )
                    recordModelTelemetry(
                        phase: .download,
                        status: .error,
                        durationMs: start.elapsedMs(),
                        modelBytes: totalKept > 0 ? Int(totalKept) : nil,
                        errorKind: .network
                    )
                    return
                case .httpStatus:
                    let existingMeta = loadResumeMetadata()
                    let existingHasResume = loadResumeData(for: file.name) != nil
                    let totalKept: Int64 = if existingHasResume, existingMeta?.fileName == file.name {
                        max(baseCompleted, existingMeta?.keptBytes ?? baseCompleted)
                    } else {
                        baseCompleted
                    }
                    state = .failed(
                        reason: Self.userFacingDownloadErrorMessage(for: failure, keptBytes: totalKept),
                        resumable: existingHasResume || baseCompleted > 0,
                        keptBytes: totalKept
                    )
                    recordModelTelemetry(
                        phase: .download,
                        status: .error,
                        durationMs: start.elapsedMs(),
                        errorKind: .httpStatus
                    )
                    return
                }
            } catch {
                activeTask = nil
                activeTaskKey = nil
                state = .failed(
                    reason: Self.userFacingDownloadErrorMessage(for: error, keptBytes: baseCompleted),
                    resumable: baseCompleted > 0,
                    keptBytes: baseCompleted
                )
                recordModelTelemetry(
                    phase: .download,
                    status: .error,
                    durationMs: start.elapsedMs(),
                    errorKind: .other
                )
                return
            }
        }

        activeTaskKey = nil
        recordModelTelemetry(
            phase: .download,
            status: .ok,
            durationMs: start.elapsedMs(),
            modelBytes: Int(totalBytes)
        )
        state = .downloaded

        if isAppForeground() {
            await runConversionPipeline()
        } else {
            activeTask = nil
        }
    }

    /// Downloads one file; keeps resume data across transient network errors and
    /// restarts cleanly from `/resolve/` only when the resume data itself is invalid
    /// (HTTP 4xx/410 or non-resumable `NSURLError`).
    private func downloadWithResumeFallback(
        file: CohereModelFile,
        resumeData: Data?,
        taskKey: String,
        destinationURL: URL,
        baseCompletedBytes: Int64,
        totalBytes: Int64
    ) async throws -> URL {
        let url = spec.downloadURL(for: file)
        let lastPublishedPercent = Mutex<Int>(-1)
        let reportProgress: @Sendable (CohereDownloadProgress) -> Void = { [weak self] progress in
            let written = baseCompletedBytes + max(0, progress.bytesWritten)
            let clamped = totalBytes > 0 ? min(1.0, max(0.0, Double(written) / Double(totalBytes))) : 0
            let percent = Int(clamped * 100.0)
            let shouldPublish = lastPublishedPercent.withLock { last -> Bool in
                guard percent != last else { return false }
                last = percent
                return true
            }
            guard shouldPublish else { return }
            let cappedWritten = min(totalBytes, written)
            Task { @MainActor [weak self] in
                guard let self, case .downloading = self.state else { return }
                self.state = .downloading(
                    progress: clamped,
                    downloadedBytes: cappedWritten,
                    totalBytes: totalBytes
                )
            }
        }

        if let resumeData, !resumeData.isEmpty {
            do {
                return try await downloader.download(
                    from: url,
                    resumeData: resumeData,
                    taskKey: taskKey,
                    destinationURL: destinationURL,
                    onProgress: reportProgress
                )
            } catch let failure as CohereDownloadFailure {
                guard failure.shouldDiscardResumeData else {
                    throw failure
                }
                // Resume data is no longer valid (HTTP 4xx/410 or non-resumable URL error):
                // clear it and restart from the canonical `/resolve/` URL.
                cohereStoreLogger.info(
                    "Cohere resume invalidated for \(file.name, privacy: .public); restarting from /resolve/"
                )
                clearResumeData()
                return try await downloader.download(
                    from: url,
                    resumeData: nil,
                    taskKey: taskKey,
                    destinationURL: destinationURL,
                    onProgress: reportProgress
                )
            }
        }

        return try await downloader.download(
            from: url,
            resumeData: nil,
            taskKey: taskKey,
            destinationURL: destinationURL,
            onProgress: reportProgress
        )
    }

    // MARK: - Conversion Pipeline

    private func runConversionPipeline() async {
        // Re-check free space before converting so download + converted outputs fit.
        if let freeSpace = availableDiskSpace(), freeSpace < spec.requiredConversionFreeSpaceBytes {
            let needed = Self.formattedSize(spec.requiredConversionFreeSpaceBytes)
            let kept = Self.directorySize(at: stagingDirectory)
            state = .failed(
                reason: "Not enough storage space. Free at least \(needed) and try again.",
                resumable: allStagedFilesExist(),
                keptBytes: kept
            )
            recordModelTelemetry(
                phase: .convert,
                status: .error,
                errorKind: .insufficientSpace
            )
            activeTask = nil
            return
        }

        let start = ContinuousClock.now
        conversionGeneration &+= 1
        let generation = conversionGeneration
        let cancelFlag = AtomicFlag()
        let expiredByBackground = AtomicFlag()
        activeConversionCancelFlag = cancelFlag
        state = .converting(progress: 0)

        let staging = stagingDirectory
        let finalDir = storageDirectory
        let converterPartial = converterPartialDirectory
        let convertClosure = factory.convert
        let smallFiles = spec.files.filter { !$0.isWeightsFile }.map(\.name)
        let currentTask = activeTask

        let bgToken = beginShortBackgroundGraceTask {
            expiredByBackground.set()
            cancelFlag.set()
            currentTask?.cancel()
        }
        defer {
            bgToken.endIfNeeded()
            if conversionGeneration == generation {
                activeConversionCancelFlag = nil
            }
        }

        let lastConvertPercent = Mutex<Int>(0)
        let reportConvertProgress: @Sendable (Double) -> Void = { [weak self] fraction in
            let clamped = min(1.0, max(0.0, fraction))
            let percent = Int(clamped * 100.0)
            let shouldPublish = lastConvertPercent.withLock { last -> Bool in
                guard percent != last else { return false }
                last = percent
                return true
            }
            guard shouldPublish else { return }
            Task { @MainActor [weak self] in
                guard let self, case .converting = self.state else { return }
                self.state = .converting(progress: clamped)
            }
        }

        do {
            // Run conversion in a structured child task off MainActor so cancellation
            // propagates immediately into `CohereConverter` without a second staging layer.
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask(priority: .userInitiated) {
                    try await Self.runConversionOffMainActor(
                        staging: staging,
                        finalDir: finalDir,
                        smallFiles: smallFiles,
                        cancelFlag: cancelFlag,
                        convertClosure: convertClosure,
                        onProgress: reportConvertProgress
                    )
                }
                try await group.next()
            }

            // `CohereConverter` writes `.cohere-ready` inside `<output>.partial`
            // before the atomic swap, so returning here means the model is already
            // committed on disk. Do not check background/task cancellation after the
            // swap; only discard if the user explicitly cancelled or deleted (`generation`
            // changed).
            guard conversionGeneration == generation else {
                if activeTask == nil {
                    clearAllPartialOutputs()
                }
                return
            }

            try? ensureStorageDirectoryExcludedFromBackup()
            let diskBytes = Self.directorySize(at: finalDir)
            state = .ready(bytes: diskBytes)
            recordModelTelemetry(
                phase: .convert,
                status: .ok,
                durationMs: start.elapsedMs(),
                modelBytes: Int(diskBytes)
            )
            activeTask = nil
        } catch {
            let wasCancelled = error is CancellationError
                || Task.isCancelled
                || cancelFlag.isSet
                || conversionGeneration != generation
            if wasCancelled {
                handleCancelledConversion(
                    generation: generation,
                    expiredByBackground: expiredByBackground.isSet
                )
                return
            }
            try? FileManager.default.removeItem(at: converterPartial)
            // Keep staging intact so conversion can be retried without re-downloading.
            let kept = Self.directorySize(at: staging)
            state = .failed(
                reason: "Couldn\u{2019}t prepare model. Try again.",
                resumable: allStagedFilesExist(),
                keptBytes: kept
            )
            recordModelTelemetry(
                phase: .convert,
                status: .error,
                durationMs: start.elapsedMs(),
                errorKind: .conversionFailed
            )
            if conversionGeneration == generation {
                activeTask = nil
            }
        }
    }

    /// Runs conversion off the main actor while remaining a structured child task so
    /// cancellation flows directly into `CohereConverter`'s `Task.checkCancellation()`.
    nonisolated private static func runConversionOffMainActor(
        staging: URL,
        finalDir: URL,
        smallFiles: [String],
        cancelFlag: AtomicFlag,
        convertClosure: @escaping @Sendable (URL, URL, @escaping @Sendable (Double) -> Void) throws -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try Task.checkCancellation()
        if cancelFlag.isSet {
            throw CancellationError()
        }

        try convertClosure(staging, finalDir, onProgress)

        // Real `CohereConverter` writes `.cohere-ready` inside `<output>.partial` and
        // atomically replaces `finalDir` (including runtime JSON files and removing
        // `staging`), making the swap the single commit point. For injected test
        // converters that write directly into `finalDir`, copy any missing small files,
        // clean up `staging`, and write `.cohere-ready` if absent.
        let fm = FileManager.default
        if fm.fileExists(atPath: staging.path) {
            for name in smallFiles {
                let src = staging.appendingPathComponent(name)
                let dst = finalDir.appendingPathComponent(name)
                if fm.fileExists(atPath: src.path), !fm.fileExists(atPath: dst.path) {
                    try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.copyItem(at: src, to: dst)
                }
            }
            try fm.removeItem(at: staging)
        }
        let readyMarker = finalDir.appendingPathComponent(readyMarkerFileName)
        if !fm.fileExists(atPath: readyMarker.path) {
            try Data("ready\n".utf8).write(to: readyMarker, options: .atomic)
        }
    }

    private func handleCancelledConversion(generation: Int, expiredByBackground: Bool) {
        if expiredByBackground {
            try? FileManager.default.removeItem(at: converterPartialDirectory)
            if conversionGeneration == generation {
                activeTask = nil
                state = allStagedFilesExist() ? .downloaded : .notDownloaded
            }
            return
        }

        // User-initiated cancel: ensure no ready marker or partial output survives
        // unless a newer download has already started.
        if activeTask == nil {
            clearAllPartialOutputs()
        }
        if conversionGeneration == generation {
            activeTask = nil
        }
    }

    // MARK: - Persistence & Helpers

    private var stagingDirectory: URL {
        storageDirectory.appendingPathComponent(Self.stagingDirectoryName, isDirectory: true)
    }

    /// Single staging directory owned by `CohereConverter` (`<output>.partial`), tracked
    /// only so cancellation and deletion clean up any interrupted converter output.
    private var converterPartialDirectory: URL {
        storageDirectory
            .deletingLastPathComponent()
            .appendingPathComponent(storageDirectory.lastPathComponent + ".partial", isDirectory: true)
    }

    private var readyMarkerURL: URL {
        storageDirectory.appendingPathComponent(Self.readyMarkerFileName)
    }

    private var resumeDataURL: URL {
        stagingDirectory.appendingPathComponent(Self.resumeDataFileName)
    }

    private var resumeMetadataURL: URL {
        stagingDirectory.appendingPathComponent(Self.resumeMetadataFileName)
    }

    private func restoreStateFromDisk() {
        // Check platform BEFORE touching `factory.support()` so Catalyst never probes Metal.
        guard isPlatformEnabled else {
            hardwareSupport = false
            state = .unsupported(reason: Self.unsupportedReasonText)
            return
        }

        if hardwareSupport == false {
            state = .unsupported(reason: Self.unsupportedReasonText)
            return
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: readyMarkerURL.path) {
            // Wipe stale converted artifacts when an existing dev install was built with an
            // older packed manifest version so Download starts cleanly with nothing left on disk.
            if let version = CohereConverter.manifestVersion(at: storageDirectory),
               version != CohereConverter.currentFormatVersion {
                try? fm.removeItem(at: storageDirectory)
                state = .notDownloaded
            } else {
                let bytes = Self.directorySize(at: storageDirectory)
                state = .ready(bytes: bytes)
            }
        } else if allStagedFilesExist() {
            state = .downloaded
        } else if let meta = loadResumeMetadata() {
            let hasData = fm.fileExists(atPath: resumeDataURL.path)
            let keptSuffix = meta.keptBytes > 0 ? " \(Self.formattedSize(meta.keptBytes)) kept." : ""
            state = .failed(
                reason: "Download paused.\(keptSuffix)",
                resumable: hasData || meta.keptBytes > 0,
                keptBytes: meta.keptBytes
            )
        } else {
            state = .notDownloaded
        }

        if hardwareSupport == nil {
            startDeviceSupportProbeIfNeeded()
        }
    }

    private func startDeviceSupportProbeIfNeeded() {
        guard isPlatformEnabled, hardwareSupport == nil, supportProbeTask == nil else { return }
        let supportClosure = factory.support
        let modelSpec = spec
        supportProbeTask = Task { @MainActor [weak self] in
            let supported = await Task.detached(priority: .utility) {
                CohereModelCatalog.isDeviceSupported(support: supportClosure(), spec: modelSpec)
            }.value
            guard let self else { return supported }
            self.hardwareSupport = supported
            self.supportProbeTask = nil
            if !supported {
                self.state = .unsupported(reason: Self.unsupportedReasonText)
            }
            return supported
        }
    }

    /// Awaits the background hardware probe if it has not completed yet.
    func resolveDeviceSupportIfNeeded() async -> Bool {
        if isPreviewFixed { return !state.isUnsupported }
        guard isPlatformEnabled else { return false }
        if let hardwareSupport {
            return hardwareSupport
        }
        startDeviceSupportProbeIfNeeded()
        if let probe = supportProbeTask {
            return await probe.value
        }
        return hardwareSupport ?? false
    }

    private func allStagedFilesExist() -> Bool {
        let fm = FileManager.default
        return spec.files.allSatisfy { file in
            fm.fileExists(atPath: stagingDirectory.appendingPathComponent(file.name).path)
        }
    }

    private func ensureStorageDirectoryExcludedFromBackup() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        var url = storageDirectory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    private func verifyFileOffMainActor(url: URL, checksum: CohereFileChecksum) async throws -> Bool {
        try await Task.detached(priority: .utility) {
            try CohereFileVerifier.verify(fileURL: url, checksum: checksum)
        }.value
    }

    private func saveResumeData(_ data: Data, fileName: String, keptBytes: Int64) {
        inMemoryResumeData = data
        inMemoryResumeFileName = fileName
        try? FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        try? data.write(to: resumeDataURL, options: .atomic)
        saveResumeMetadataOnly(fileName: fileName, keptBytes: keptBytes)
    }

    private func saveResumeMetadataOnly(fileName: String, keptBytes: Int64) {
        let meta = CohereResumeMetadata(fileName: fileName, keptBytes: keptBytes)
        if let encoded = try? JSONEncoder().encode(meta) {
            try? encoded.write(to: resumeMetadataURL, options: .atomic)
        }
    }

    private func loadResumeData(for fileName: String) -> Data? {
        if inMemoryResumeFileName == fileName, let inMemoryResumeData {
            return inMemoryResumeData
        }
        guard let meta = loadResumeMetadata(), meta.fileName == fileName else {
            return nil
        }
        return try? Data(contentsOf: resumeDataURL)
    }

    private func loadResumeMetadata() -> CohereResumeMetadata? {
        guard let data = try? Data(contentsOf: resumeMetadataURL) else { return nil }
        return try? JSONDecoder().decode(CohereResumeMetadata.self, from: data)
    }

    private func clearResumeData() {
        inMemoryResumeData = nil
        inMemoryResumeFileName = nil
        try? FileManager.default.removeItem(at: resumeDataURL)
        try? FileManager.default.removeItem(at: resumeMetadataURL)
    }

    private func clearAllPartialOutputs() {
        clearResumeData()
        try? FileManager.default.removeItem(at: stagingDirectory)
        try? FileManager.default.removeItem(at: converterPartialDirectory)
        try? FileManager.default.removeItem(at: storageDirectory)
    }

    private func beginShortBackgroundGraceTask(
        onExpire: @escaping @Sendable () -> Void
    ) -> BackgroundTaskToken {
        let token = BackgroundTaskToken(endHandler: endBackgroundTaskHandler)
        let id = beginBackgroundTaskHandler("CohereModelConvert") {
            onExpire()
            token.endIfNeeded()
        }
        token.set(id)
        return token
    }

    /// Maps transport errors to short, sentence-case copy instead of joining system text.
    static func userFacingDownloadErrorMessage(
        for failure: CohereDownloadFailure,
        keptBytes: Int64
    ) -> String {
        let base: String
        switch failure {
        case .cancelled:
            base = "Download cancelled."
        case .network(_, let urlErrorCode, _, _):
            switch urlErrorCode {
            case NSURLErrorTimedOut:
                base = "Download timed out. Check your connection."
            case NSURLErrorSecureConnectionFailed,
                 NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateUntrusted,
                 NSURLErrorServerCertificateHasUnknownRoot,
                 NSURLErrorServerCertificateNotYetValid:
                base = "Download stopped. Couldn\u{2019}t reach the server securely."
            default:
                base = "Download stopped. Check your connection."
            }
        case .httpStatus(let code, _, _):
            if code == 429 || (500...599).contains(code) {
                base = "Download server is busy. Try again later."
            } else if (400...499).contains(code) {
                base = "Download couldn\u{2019}t be completed. Try again."
            } else {
                base = "Download stopped. Try again."
            }
        }
        guard keptBytes > 0 else { return base }
        return "\(base) \(formattedSize(keptBytes)) kept."
    }

    static func userFacingDownloadErrorMessage(
        for error: Error,
        keptBytes: Int64
    ) -> String {
        if let failure = error as? CohereDownloadFailure {
            return userFacingDownloadErrorMessage(for: failure, keptBytes: keptBytes)
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return userFacingDownloadErrorMessage(
                for: .network(message: "", urlErrorCode: nsError.code, resumeData: nil, keptBytes: keptBytes),
                keptBytes: keptBytes
            )
        }
        let base = "Download stopped. Try again."
        guard keptBytes > 0 else { return base }
        return "\(base) \(formattedSize(keptBytes)) kept."
    }

    private func recordModelTelemetry(
        phase: AppCohereModel.Phase,
        status: AppCohereModel.Status,
        durationMs: Int? = nil,
        modelBytes: Int? = nil,
        errorKind: TelemetryTag.ErrorKind? = nil
    ) {
        Telemetry.record(
            AppCohereModel(
                durationMs: durationMs.map { Double(max(0, $0)) },
                modelBytes: modelBytes,
                sttModel: spec.id,
                phase: phase,
                status: status,
                errorKind: errorKind
            )
        )
    }

    // MARK: - Formatting & System Probes

    static func formattedSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        formatter.includesUnit = true
        formatter.isAdaptive = false
        return formatter.string(fromByteCount: max(0, bytes))
    }

    static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else {
                continue
            }
            total += Int64(size)
        }
        return total
    }

    nonisolated static func defaultAvailableDiskSpace() -> Int64? {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    nonisolated static func probeExpensiveNetwork() async -> Bool {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let resumed = Mutex(false)
            monitor.pathUpdateHandler = { path in
                let shouldResume = resumed.withLock { already in
                    if already { return false }
                    already = true
                    return true
                }
                guard shouldResume else { return }
                monitor.cancel()
                continuation.resume(returning: path.isExpensive)
            }
            monitor.start(queue: DispatchQueue(label: "oppi.cohere.path-probe", qos: .utility))
        }
    }
}
