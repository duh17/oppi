import CryptoKit
import Darwin
import Foundation
import UIKit

/// Content-independent snapshot of regular files under a local page folder:
/// relative path, byte size, and nanosecond modification timestamp.
///
/// Symlinks (files and directories), hidden entries (names starting with `.`),
/// and `node_modules` are skipped without following or descending into them.
/// Traversal runs level-order (BFS) with lexicographically sorted entry names
/// per directory, capped at `maxFiles` files and `maxDepth` subfolder levels so
/// polling stays cheap and deterministic even on large directories.
struct SandboxWebFolderFingerprint: Equatable, Hashable, Sendable {
    static let defaultMaxFiles = 500
    static let defaultMaxDepth = 6

    /// SHA-256 digest over the visited `(relativePath, size, mtimeSec, mtimeNsec)` tuples.
    let digest: Data
    /// Number of regular files included in `digest`.
    let fileCount: Int
    /// True when traversal stopped because `maxFiles` or the directory cap was reached.
    let wasCapped: Bool

    /// Scans `rootRealPath` (already pinned with `realpath` at watcher creation)
    /// without following symlinks at the root or anywhere below it.
    static func compute(
        rootURL: URL,
        rootRealPath: String,
        maxFiles: Int = defaultMaxFiles,
        maxDepth: Int = defaultMaxDepth
    ) -> Self? {
        let didAccess = rootURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess { rootURL.stopAccessingSecurityScopedResource() }
        }

        let fileLimit = max(0, maxFiles)
        let depthLimit = max(0, maxDepth)
        let directoryLimit = max(fileLimit, depthLimit + 1)

        // Open pinned root with O_NOFOLLOW so a swapped-in root symlink is refused.
        let rootFD = Darwin.open(rootRealPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard rootFD >= 0 else { return nil }
        defer { Darwin.close(rootFD) }

        var rootInfo = stat()
        guard fstat(rootFD, &rootInfo) == 0, (rootInfo.st_mode & S_IFMT) == S_IFDIR else {
            return nil
        }

        var hasher = SHA256()
        var fileCount = 0
        var wasCapped = false
        var scannedDirectories = 0

        // Level-order queue of (relative directory path, depth from root).
        var queue: [(relativeDir: String, depth: Int)] = [("", 0)]
        var queueHead = 0

        while queueHead < queue.count {
            if fileCount >= fileLimit {
                wasCapped = true
                break
            }

            let current = queue[queueHead]
            queueHead += 1
            scannedDirectories += 1

            let dirFD: Int32
            if current.relativeDir.isEmpty {
                dirFD = Darwin.dup(rootFD)
            } else {
                dirFD = openSubdirectory(relativeDir: current.relativeDir, fromRootFD: rootFD)
            }
            guard dirFD >= 0 else { continue }

            guard let dir = fdopendir(dirFD) else {
                Darwin.close(dirFD)
                continue
            }
            defer { closedir(dir) }

            let names = sortedEntryNames(in: dir)
            let rawDirFD = dirfd(dir)

            for name in names {
                var info = stat()
                let statOK = name.withCString { cName in
                    fstatat(rawDirFD, cName, &info, AT_SYMLINK_NOFOLLOW) == 0
                }
                guard statOK else { continue }

                let fileType = info.st_mode & S_IFMT
                if fileType == S_IFLNK {
                    continue
                }

                let relativePath = current.relativeDir.isEmpty
                    ? name
                    : "\(current.relativeDir)/\(name)"

                if fileType == S_IFREG {
                    if fileCount >= fileLimit {
                        wasCapped = true
                        break
                    }
                    hashEntry(
                        into: &hasher,
                        relativePath: relativePath,
                        size: info.st_size,
                        mtimeSec: info.st_mtimespec.tv_sec,
                        mtimeNsec: info.st_mtimespec.tv_nsec
                    )
                    fileCount += 1
                } else if fileType == S_IFDIR {
                    if current.depth < depthLimit {
                        let pendingDirectories = queue.count - queueHead
                        if scannedDirectories + pendingDirectories < directoryLimit {
                            queue.append((relativePath, current.depth + 1))
                        } else {
                            wasCapped = true
                        }
                    }
                }
            }
        }

        return Self(
            digest: Data(hasher.finalize()),
            fileCount: fileCount,
            wasCapped: wasCapped
        )
    }

    static func realpathString(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func openSubdirectory(relativeDir: String, fromRootFD rootFD: Int32) -> Int32 {
        var fd = Darwin.dup(rootFD)
        guard fd >= 0 else { return -1 }

        for component in relativeDir.split(separator: "/") {
            let next = String(component).withCString { cName in
                openat(fd, cName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            }
            Darwin.close(fd)
            guard next >= 0 else { return -1 }
            var info = stat()
            guard fstat(next, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                Darwin.close(next)
                return -1
            }
            fd = next
        }
        return fd
    }

    private static func sortedEntryNames(in dir: UnsafeMutablePointer<DIR>) -> [String] {
        var names: [String] = []
        while let entry = readdir(dir) {
            let nameLength = Int(entry.pointee.d_namlen)
            guard nameLength > 0 else { continue }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                let raw = UnsafeRawBufferPointer(start: ptr, count: nameLength)
                return String(decoding: raw, as: UTF8.self)
            }
            if name.hasPrefix(".") || name == "node_modules" {
                continue
            }
            names.append(name)
        }
        names.sort()
        return names
    }

    private static func hashEntry(
        into hasher: inout SHA256,
        relativePath: String,
        size: off_t,
        mtimeSec: Int,
        mtimeNsec: Int
    ) {
        hasher.update(data: Data(relativePath.utf8))
        var separator: UInt8 = 0
        withUnsafeBytes(of: &separator) { hasher.update(bufferPointer: $0) }
        var leSize = Int64(size).littleEndian
        withUnsafeBytes(of: &leSize) { hasher.update(bufferPointer: $0) }
        var leSec = Int64(mtimeSec).littleEndian
        withUnsafeBytes(of: &leSec) { hasher.update(bufferPointer: $0) }
        var leNsec = Int64(mtimeNsec).littleEndian
        withUnsafeBytes(of: &leNsec) { hasher.update(bufferPointer: $0) }
        var newline: UInt8 = 0x0A
        withUnsafeBytes(of: &newline) { hasher.update(bufferPointer: $0) }
    }
}

/// Deterministic debounce state machine for local folder fingerprint polling.
///
/// Fires once a changed fingerprint has stayed identical for `debounceInterval`
/// so multi-file writes reload once.
struct SandboxWebFolderReloadDebouncer<Fingerprint: Equatable & Sendable>: Sendable {
    let debounceInterval: Duration
    private(set) var committedFingerprint: Fingerprint?
    private(set) var pendingFingerprint: Fingerprint?
    private var pendingSince: Duration?

    init(debounceInterval: Duration = .milliseconds(300)) {
        self.debounceInterval = debounceInterval
    }

    /// Records a polled fingerprint at monotonic timestamp `now`.
    /// Returns `true` when the fingerprint has changed and stayed stable for `debounceInterval`.
    mutating func tick(fingerprint: Fingerprint?, at now: Duration) -> Bool {
        guard let fingerprint else { return false }

        guard let committed = committedFingerprint else {
            committedFingerprint = fingerprint
            pendingFingerprint = nil
            pendingSince = nil
            return false
        }

        if fingerprint == committed {
            pendingFingerprint = nil
            pendingSince = nil
            return false
        }

        if fingerprint == pendingFingerprint, let since = pendingSince {
            if now - since >= debounceInterval {
                committedFingerprint = fingerprint
                pendingFingerprint = nil
                pendingSince = nil
                return true
            }
            return false
        }

        pendingFingerprint = fingerprint
        pendingSince = now
        return false
    }

    /// Resets the committed baseline (e.g. after a caller-initiated reload) without firing.
    mutating func resetBaseline(to fingerprint: Fingerprint?) {
        if let fingerprint {
            committedFingerprint = fingerprint
        }
        pendingFingerprint = nil
        pendingSince = nil
    }

    /// Remaining time before a pending change settles, or `nil` when idle.
    func remainingDebounce(at now: Duration) -> Duration? {
        guard let since = pendingSince else { return nil }
        let elapsed = now - since
        if elapsed >= debounceInterval {
            return .zero
        }
        return debounceInterval - elapsed
    }
}

/// Polls a local page folder off the main actor while its view is on screen in a
/// foreground window scene and fires `onReload` on the main actor after a change stabilizes.
///
/// Stops polling when disabled, when the view leaves its window, when its window scene
/// enters the background, or when the watcher deallocates. Preserves the last committed
/// fingerprint across pauses so edits made while off screen still reload when the view returns.
@MainActor
final class SandboxWebFolderWatcher {
    static let defaultPollInterval: Duration = .milliseconds(500)
    static let defaultDebounceInterval: Duration = .milliseconds(300)

    private let rootURL: URL
    private let rootRealPath: String?
    private let pollInterval: Duration
    private let maxFiles: Int
    private let maxDepth: Int
    private let notificationCenter: NotificationCenter
    private let onReload: @MainActor () -> Void

    private var debouncer: SandboxWebFolderReloadDebouncer<SandboxWebFolderFingerprint>
    private var pollTask: Task<Void, Never>?
    private var baselineTask: Task<Void, Never>?
    private var isEnabled: Bool
    private var isViewOnScreen = false
    private var isSceneBackgrounded = false
    private weak var observedScene: UIWindowScene?
    private let startInstant = ContinuousClock.now
    private var lifecycleObservers: [NSObjectProtocol] = []

    var isPolling: Bool { pollTask != nil }

    static func isBackgroundState(_ state: UIScene.ActivationState) -> Bool {
        switch state {
        case .foregroundActive, .foregroundInactive:
            false
        case .background, .unattached:
            true
        @unknown default:
            false
        }
    }

    init(
        rootURL: URL,
        pollInterval: Duration = defaultPollInterval,
        debounceInterval: Duration = defaultDebounceInterval,
        maxFiles: Int = SandboxWebFolderFingerprint.defaultMaxFiles,
        maxDepth: Int = SandboxWebFolderFingerprint.defaultMaxDepth,
        isEnabled: Bool = true,
        notificationCenter: NotificationCenter = .default,
        onReload: @escaping @MainActor () -> Void
    ) {
        let standardized = rootURL.standardizedFileURL
        self.rootURL = standardized
        let didAccess = standardized.startAccessingSecurityScopedResource()
        defer {
            if didAccess { standardized.stopAccessingSecurityScopedResource() }
        }
        self.rootRealPath = SandboxWebFolderFingerprint.realpathString(standardized.path)
        self.pollInterval = pollInterval
        self.maxFiles = maxFiles
        self.maxDepth = maxDepth
        self.isEnabled = isEnabled
        self.notificationCenter = notificationCenter
        self.onReload = onReload
        self.debouncer = SandboxWebFolderReloadDebouncer(debounceInterval: debounceInterval)
    }

    isolated deinit {
        pollTask?.cancel()
        baselineTask?.cancel()
        lifecycleObservers.forEach(notificationCenter.removeObserver)
    }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        syncPollingState()
    }

    /// Updates window attachment and observes scene foreground/background lifecycle
    /// for the view's own `UIWindowScene` so backgrounded windows stop polling.
    func updateAttachment(onScreen: Bool, windowScene: UIWindowScene?) {
        isViewOnScreen = onScreen
        let targetScene = onScreen ? windowScene : nil
        if observedScene !== targetScene {
            removeSceneObservers()
            observedScene = targetScene
            if let targetScene {
                isSceneBackgrounded = Self.isBackgroundState(targetScene.activationState)
                installSceneObservers(for: targetScene)
            } else {
                isSceneBackgrounded = false
            }
        }
        syncPollingState()
    }

    /// Captures the current folder fingerprint as the baseline so an explicit
    /// reload does not trigger a redundant live reload right after.
    func captureBaselineNow() {
        guard let rootRealPath else { return }
        baselineTask?.cancel()
        let rootURL = self.rootURL
        let maxFiles = self.maxFiles
        let maxDepth = self.maxDepth
        baselineTask = Task { @MainActor [weak self] in
            let fingerprint = await Task.detached(priority: .utility) {
                SandboxWebFolderFingerprint.compute(
                    rootURL: rootURL,
                    rootRealPath: rootRealPath,
                    maxFiles: maxFiles,
                    maxDepth: maxDepth
                )
            }.value
            guard let self, !Task.isCancelled else { return }
            self.debouncer.resetBaseline(to: fingerprint)
        }
    }

    private func installSceneObservers(for scene: UIWindowScene) {
        lifecycleObservers.append(
            notificationCenter.addObserver(
                forName: UIScene.didEnterBackgroundNotification,
                object: scene,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.setSceneBackgrounded(true) }
            }
        )
        lifecycleObservers.append(
            notificationCenter.addObserver(
                forName: UIScene.willEnterForegroundNotification,
                object: scene,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.setSceneBackgrounded(false) }
            }
        )
    }

    private func removeSceneObservers() {
        lifecycleObservers.forEach(notificationCenter.removeObserver)
        lifecycleObservers.removeAll()
    }

    private func setSceneBackgrounded(_ backgrounded: Bool) {
        guard isSceneBackgrounded != backgrounded else { return }
        isSceneBackgrounded = backgrounded
        syncPollingState()
    }

    private func syncPollingState() {
        if isEnabled && isViewOnScreen && !isSceneBackgrounded {
            startPolling()
        } else {
            stopPolling()
        }
    }

    private func startPolling() {
        guard pollTask == nil, let rootRealPath else { return }
        let rootURL = self.rootURL
        let maxFiles = self.maxFiles
        let maxDepth = self.maxDepth
        let pollInterval = self.pollInterval
        let startInstant = self.startInstant

        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let fingerprint = await Task.detached(priority: .utility) {
                    SandboxWebFolderFingerprint.compute(
                        rootURL: rootURL,
                        rootRealPath: rootRealPath,
                        maxFiles: maxFiles,
                        maxDepth: maxDepth
                    )
                }.value

                guard let self, !Task.isCancelled else { return }

                let now = startInstant.duration(to: .now)
                if self.debouncer.tick(fingerprint: fingerprint, at: now) {
                    self.onReload()
                }

                let sleepDuration: Duration
                if let remaining = self.debouncer.remainingDebounce(at: now) {
                    sleepDuration = min(pollInterval, max(remaining, .milliseconds(50)))
                } else {
                    sleepDuration = pollInterval
                }

                do {
                    try await Task.sleep(for: sleepDuration)
                } catch {
                    return
                }
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }
}
