import CryptoKit
import Foundation
import Synchronization

/// Progress update reported while downloading a Cohere snapshot file.
struct CohereDownloadProgress: Sendable, Equatable {
    let bytesWritten: Int64
    let totalBytesExpected: Int64
}

/// Download failure carrying optional URLSession resume data and kept byte count.
enum CohereDownloadFailure: LocalizedError, Sendable {
    case network(message: String, urlErrorCode: Int? = nil, resumeData: Data?, keptBytes: Int64)
    case httpStatus(code: Int, resumeData: Data?, keptBytes: Int64)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .network(let message, _, _, _):
            return message
        case .httpStatus(let code, _, _):
            return "Download failed with HTTP \(code)."
        case .cancelled:
            return "Download cancelled."
        }
    }

    var resumeData: Data? {
        switch self {
        case .network(_, _, let data, _), .httpStatus(_, let data, _):
            return data
        case .cancelled:
            return nil
        }
    }

    var keptBytes: Int64 {
        switch self {
        case .network(_, _, _, let kept), .httpStatus(_, _, let kept):
            return kept
        case .cancelled:
            return 0
        }
    }

    /// True only when saved resume data is invalid/expired (HTTP 4xx such as 403/410/416
    /// or non-resumable URLSession download/file errors) and the transfer must restart
    /// cleanly from `/resolve/`. Transient network errors return false so kept bytes stay.
    var shouldDiscardResumeData: Bool {
        switch self {
        case .httpStatus(let code, _, _):
            return (400...499).contains(code)
        case .network(_, let urlErrorCode, _, _):
            guard let code = urlErrorCode else { return false }
            switch code {
            case NSURLErrorCannotCreateFile,
                 NSURLErrorCannotOpenFile,
                 NSURLErrorCannotCloseFile,
                 NSURLErrorCannotWriteToFile,
                 NSURLErrorCannotRemoveFile,
                 NSURLErrorCannotMoveFile,
                 NSURLErrorDownloadDecodingFailedMidStream,
                 NSURLErrorDownloadDecodingFailedToComplete,
                 NSURLErrorCannotDecodeRawData,
                 NSURLErrorCannotDecodeContentData,
                 NSURLErrorCannotParseResponse,
                 NSURLErrorFileDoesNotExist,
                 NSURLErrorResourceUnavailable,
                 NSURLErrorZeroByteResource,
                 NSURLErrorBadURL:
                return true
            default:
                return false
            }
        case .cancelled:
            return false
        }
    }
}

/// Transport contract for downloading Cohere model files (background URLSession in production, fakes in tests).
protocol CohereModelDownloading: Sendable {
    func download(
        from url: URL,
        resumeData: Data?,
        taskKey: String,
        destinationURL: URL,
        onProgress: @escaping @Sendable (CohereDownloadProgress) -> Void
    ) async throws -> URL

    func cancel(taskKey: String)

    func finishEventsWhenDelivered(_ completion: @escaping @Sendable () -> Void)
}

/// Streamed file checksum verifier for Hugging Face LFS (SHA-256) and git blobs (SHA-1).
enum CohereFileVerifier {
    private static let chunkSize = 1_048_576 // 1 MiB

    /// Computes and compares the checksum of `fileURL` without loading the file into memory.
    static func verify(fileURL: URL, checksum: CohereFileChecksum) throws -> Bool {
        switch checksum {
        case .sha256(let expected):
            let actual = try sha256Hex(of: fileURL)
            return actual.lowercased() == expected.lowercased()
        case .gitBlobSHA1(let expected):
            let actual = try gitBlobSHA1Hex(of: fileURL)
            return actual.lowercased() == expected.lowercased()
        }
    }

    static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try autoreleasepool { try handle.read(upToCount: chunkSize) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hexString(hasher.finalize())
    }

    static func gitBlobSHA1Hex(of fileURL: URL) throws -> String {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = Insecure.SHA1()
        hasher.update(data: Data("blob \(size)\0".utf8))
        while true {
            let chunk = try autoreleasepool { try handle.read(upToCount: chunkSize) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hexString(hasher.finalize())
    }

    private static func hexString<D: Digest>(_ digest: D) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Background `URLSession` download transport for Cohere model artifacts.
///
/// Uses identifier `<bundle id>.cohere-models`, `sessionSendsLaunchEvents = true`,
/// and `isDiscretionary = false` so user-initiated model downloads keep running
/// in the background and wake the app on completion via
/// `AppDelegate.application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
final class BackgroundCohereModelDownloader: NSObject, URLSessionDownloadDelegate, CohereModelDownloading, @unchecked Sendable {
    static let backgroundIdentifier = "\(Bundle.main.bundleIdentifier ?? "dev.chenda.Oppi").cohere-models"

    static let shared = BackgroundCohereModelDownloader()

    private struct PendingTask {
        let taskKey: String
        let destinationURL: URL
        let onProgress: @Sendable (CohereDownloadProgress) -> Void
        let continuation: CheckedContinuation<URL, Error>
        var task: URLSessionDownloadTask?
        var moveError: Error?
        var httpFailureCode: Int?
        var movedDestination: URL?
    }

    private let pendingByTaskID = Mutex<[Int: PendingTask]>([:])
    private let taskIDByKey = Mutex<[String: Int]>([:])
    private let orphanDestinations = Mutex<[String: URL]>([:])
    private let finishBackgroundEvents = Mutex<(@Sendable () -> Void)?>(nil)
    private let configuration: URLSessionConfiguration
    private lazy var session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)

    init(configuration: URLSessionConfiguration? = nil) {
        if let configuration {
            self.configuration = configuration
        } else {
            let bg = URLSessionConfiguration.background(withIdentifier: Self.backgroundIdentifier)
            bg.isDiscretionary = false
            bg.sessionSendsLaunchEvents = true
            bg.allowsExpensiveNetworkAccess = true
            bg.waitsForConnectivity = false
            bg.timeoutIntervalForRequest = 120
            bg.timeoutIntervalForResource = 7 * 24 * 60 * 60
            self.configuration = bg
        }
        super.init()
        _ = session
    }

    func finishEventsWhenDelivered(_ completion: @escaping @Sendable () -> Void) {
        finishBackgroundEvents.withLock { $0 = completion }
    }

    func download(
        from url: URL,
        resumeData: Data?,
        taskKey: String,
        destinationURL: URL,
        onProgress: @escaping @Sendable (CohereDownloadProgress) -> Void
    ) async throws -> URL {
        // Pick up a file that already completed while the app was suspended.
        if let orphan = orphanDestinations.withLock({ $0.removeValue(forKey: taskKey) }),
           FileManager.default.fileExists(atPath: orphan.path) {
            try Self.moveFileAtomically(from: orphan, to: destinationURL)
            return destinationURL
        }

        // Reattach to an already-running background task for this key if present.
        let existingTasks = await session.allTasks
        if let existing = existingTasks.first(where: {
            $0.taskDescription == taskKey && $0.state == .running
        }) as? URLSessionDownloadTask {
            return try await attach(
                existing,
                taskKey: taskKey,
                destinationURL: destinationURL,
                onProgress: onProgress
            )
        }

        let task: URLSessionDownloadTask = if let resumeData, !resumeData.isEmpty {
            session.downloadTask(withResumeData: resumeData)
        } else {
            session.downloadTask(with: url)
        }
        task.taskDescription = taskKey

        return try await attach(
            task,
            taskKey: taskKey,
            destinationURL: destinationURL,
            onProgress: onProgress,
            shouldResume: true
        )
    }

    func cancel(taskKey: String) {
        let task: URLSessionDownloadTask? = pendingByTaskID.withLock { pending in
            guard let id = taskIDByKey.withLock({ $0[taskKey] }) else { return nil }
            return pending[id]?.task
        }
        task?.cancel()
    }

    private func attach(
        _ task: URLSessionDownloadTask,
        taskKey: String,
        destinationURL: URL,
        onProgress: @escaping @Sendable (CohereDownloadProgress) -> Void,
        shouldResume: Bool = false
    ) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pendingByTaskID.withLock { pending in
                    pending[task.taskIdentifier] = PendingTask(
                        taskKey: taskKey,
                        destinationURL: destinationURL,
                        onProgress: onProgress,
                        continuation: continuation,
                        task: task
                    )
                }
                taskIDByKey.withLock { $0[taskKey] = task.taskIdentifier }
                if shouldResume {
                    task.resume()
                } else if task.state == .completed {
                    urlSession(session, task: task, didCompleteWithError: task.error)
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: - URLSessionDownloadDelegate

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let progress = pendingByTaskID.withLock { $0[downloadTask.taskIdentifier]?.onProgress }
        progress?(CohereDownloadProgress(
            bytesWritten: totalBytesWritten,
            totalBytesExpected: totalBytesExpectedToWrite
        ))
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            pendingByTaskID.withLock { pending in
                pending[downloadTask.taskIdentifier]?.httpFailureCode = http.statusCode
            }
            try? FileManager.default.removeItem(at: location)
            return
        }

        let destination = pendingByTaskID.withLock { $0[downloadTask.taskIdentifier]?.destinationURL }
        if let destination {
            do {
                try Self.moveFileAtomically(from: location, to: destination)
                pendingByTaskID.withLock { pending in
                    pending[downloadTask.taskIdentifier]?.movedDestination = destination
                }
            } catch {
                pendingByTaskID.withLock { pending in
                    pending[downloadTask.taskIdentifier]?.moveError = error
                }
            }
        } else if let key = downloadTask.taskDescription {
            // App relaunched in background before any caller awaited this task.
            // Preserve the file out of URLSession's ephemeral temp location.
            let orphanDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("cohere-bg-orphans", isDirectory: true)
            let safeName = key.replacingOccurrences(of: "/", with: "_")
            let orphanURL = orphanDir.appendingPathComponent(safeName)
            if (try? Self.moveFileAtomically(from: location, to: orphanURL)) != nil {
                orphanDestinations.withLock { $0[key] = orphanURL }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let finished = pendingByTaskID.withLock({ $0.removeValue(forKey: task.taskIdentifier) }) else {
            return
        }
        taskIDByKey.withLock { keys in
            if keys[finished.taskKey] == task.taskIdentifier {
                keys.removeValue(forKey: finished.taskKey)
            }
        }

        if let error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
                finished.continuation.resume(throwing: CohereDownloadFailure.cancelled)
                return
            }
            let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
            let keptBytes = max(0, task.countOfBytesReceived)
            let urlErrorCode = nsError.domain == NSURLErrorDomain ? nsError.code : nil
            finished.continuation.resume(
                throwing: CohereDownloadFailure.network(
                    message: error.localizedDescription,
                    urlErrorCode: urlErrorCode,
                    resumeData: resumeData,
                    keptBytes: keptBytes
                )
            )
            return
        }

        if let code = finished.httpFailureCode {
            finished.continuation.resume(
                throwing: CohereDownloadFailure.httpStatus(
                    code: code,
                    resumeData: nil,
                    keptBytes: 0
                )
            )
            return
        }

        if let moveError = finished.moveError {
            finished.continuation.resume(
                throwing: CohereDownloadFailure.network(
                    message: moveError.localizedDescription,
                    resumeData: nil,
                    keptBytes: 0
                )
            )
            return
        }

        if let moved = finished.movedDestination {
            finished.continuation.resume(returning: moved)
        } else {
            finished.continuation.resume(
                throwing: CohereDownloadFailure.network(
                    message: "Download completed without output file.",
                    resumeData: nil,
                    keptBytes: 0
                )
            )
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard let completion = finishBackgroundEvents.withLock({ value in
            defer { value = nil }
            return value
        }) else { return }
        DispatchQueue.main.async(execute: completion)
    }

    private static func moveFileAtomically(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: source, to: destination)
    }
}
