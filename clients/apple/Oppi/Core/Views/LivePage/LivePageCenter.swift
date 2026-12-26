import UIKit

/// Where a page can be shown running (`NativeMarkdownPageView`).
@MainActor
protocol LivePageSpot: AnyObject {
    var page: LivePageID? { get }
    /// How much of its page shows and how far that is from the middle; nil while none does, or
    /// while it has nothing to run.
    var sight: LivePageSight? { get }
    /// A finger, or what is left of its stroke, moves what the spot is in.
    var isMoving: Bool { get }
    func makeHost() async throws -> LivePageHost
    /// The page as its file is now, by a hash of it.
    func currentRevision() async -> Int?
    /// Shows `host` running.
    func show(_ host: LivePageHost)
    /// Shows a still of its page from now on; the host went to another spot, or away.
    func rest()
    func failed(_ error: any Error)
    /// The person said yes to a question; it may be this spot's too.
    func answered()
}

struct LivePageSight: Equatable {
    /// 0 to 1, of the page's box.
    let shown: CGFloat
    /// From the middle of the window, in points.
    let distance: CGFloat
    /// Its window has room for two.
    let isWide: Bool
}

/// Decides which embedded pages run, app-wide: each is a web process of its own, and a page may
/// take hundreds of megabytes. One runs in a narrow window, two in a wide one, full screen
/// included; the rest are stills.
///
/// - Nothing starts or stops while the document moves. Once it rests, a page tapped last comes
///   first, then one that runs and is still half in sight, then the one nearest the middle.
/// - A page that left the screen stays for `parkedFor`, while there is room, so a glance away or a
///   row built anew loses nothing. Then its process ends, and it starts again from its file.
/// - A memory warning ends all but the one in full screen; for `restAfterWarning`, only a tap starts one.
/// - A page whose process ended starts again by itself twice, then waits for a tap.
@MainActor
final class LivePageCenter {
    static let shared = LivePageCenter()

    struct Timing {
        var rest: Duration = .milliseconds(200)
        var parkedFor: Duration = .seconds(10)
        var restAfterWarning: Duration = .seconds(60)
    }

    private final class Running {
        let host: LivePageHost
        weak var spot: (any LivePageSpot)?
        var isFullScreen = false
        var parkedSince: ContinuousClock.Instant?

        init(_ host: LivePageHost, spot: any LivePageSpot) {
            self.host = host
            self.spot = spot
        }
    }

    private let timing: Timing
    private var spots = NSHashTable<AnyObject>.weakObjects()
    private var running: [LivePageID: Running] = [:]
    private var starting: [LivePageID: Task<Void, Never>] = [:]
    private var crashes: [LivePageID: Int] = [:]
    private var tapped: [LivePageID] = []
    private var warnedAt: ContinuousClock.Instant?
    private var next: Task<Void, Never>?
    private var nextAt: ContinuousClock.Instant?
    private var observers: [any NSObjectProtocol] = []
    /// Whether a lock stands before the place of a page.
    private let isLocked: @MainActor (LivePageID) -> Bool

    private static let retries = 2

    init(timing: Timing = Timing(), isLocked: @escaping @MainActor (LivePageID) -> Bool = LivePageCenter.standsBehindLock) {
        self.timing = timing
        self.isLocked = isLocked
        observers = [
            NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.memoryWarning() } },
            // Time in another app doesn't count: iOS ends the page there when it needs the memory.
            NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.cameBack() } },
        ]
    }

    private static func standsBehindLock(_ page: LivePageID) -> Bool {
        if AppLockService.shared.isLocked { return true }
        guard let server = page.server, let session = page.session else { return false }
        return ScopedLockService.shared.isLocked(.session(serverId: server, workspaceId: page.workspace, sessionId: session, isIncognito: false))
    }

    private func cameBack() {
        for entry in running.values where entry.parkedSince != nil { entry.parkedSince = .now }
    }

    isolated deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        next?.cancel()
    }

    // MARK: What spots say

    /// `spot` came, moved, went or has another page: looks again once all is at rest.
    func changed(_ spot: any LivePageSpot) {
        spots.add(spot)
        look(after: timing.rest)
    }

    /// `spot` shows its page for the first time, a new message's say: when the file changed since the
    /// page was started, it starts anew, wherever it runs.
    func added(_ spot: any LivePageSpot) {
        changed(spot)
        guard let page = spot.page, let entry = running[page], !entry.isFullScreen else { return }
        Task { [weak self, weak spot] in
            guard let now = await spot?.currentRevision(), let self, let entry = running[page], !entry.isFullScreen,
                  entry.host.revision != now else { return }
            end(page)
            look(after: .zero)
        }
    }

    /// `spot` is gone for good, or shows another page.
    func left(_ spot: any LivePageSpot) {
        spots.remove(spot)
        look(after: timing.rest)
    }

    /// The person tapped the still in `spot`.
    func tapped(_ spot: any LivePageSpot) {
        guard let page = spot.page else { return }
        prefer(page)
        crashes[page] = nil
        LivePageLayout.stopsByItself(page, false)
        spots.add(spot)
        look(after: .zero)
    }

    func isRunning(_ page: LivePageID, in spot: any LivePageSpot) -> Bool {
        running[page].map { $0.spot === spot && !$0.isFullScreen } ?? false
    }

    // MARK: Full screen

    /// The page of `spot` for full screen: the running one as it stands, else a new one. It is the
    /// full screen's until `leaveFullScreen`.
    func enterFullScreen(_ spot: any LivePageSpot) async throws -> LivePageHost? {
        guard let page = spot.page else { return nil }
        prefer(page)
        starting.removeValue(forKey: page)?.cancel()
        let entry: Running
        if let known = running[page] {
            entry = known
        } else {
            let host = try await spot.makeHost()
            // Started in the document meanwhile: there is one of each.
            if let known = running[page] {
                host.end()
                entry = known
            } else {
                starting.removeValue(forKey: page)?.cancel()
                entry = Running(host, spot: spot)
                running[page] = entry
            }
        }
        entry.isFullScreen = true
        entry.parkedSince = nil
        entry.spot?.rest()
        makeRoom(1)
        look(after: timing.rest)
        return entry.host
    }

    func leaveFullScreen(_ host: LivePageHost) {
        guard let (_, entry) = running.first(where: { $0.value.host === host }) else { return }
        entry.isFullScreen = false
        entry.parkedSince = .now
        look(after: .zero)
    }

    /// The page of `host` runs in circles: it ends, and starts again only when the person asks, also after the app was closed.
    func stuck(_ host: LivePageHost) {
        guard let (page, entry) = running.first(where: { $0.value.host === host }) else { return }
        LivePageLayout.stopsByItself(page, true)
        end(page)
        entry.spot?.failed(LivePageError.stuck)
        look(after: timing.rest)
    }

    /// The process of `host` ended, or it never came up.
    func ended(_ host: LivePageHost) {
        guard let (page, entry) = running.first(where: { $0.value.host === host }) else { return }
        crashes[page, default: 0] += 1
        end(page)
        if crashes[page, default: 0] > Self.retries { entry.spot?.failed(LivePageError.unreadable) }
        look(after: timing.rest)
    }

    // MARK: Who runs

    private var all: [any LivePageSpot] { spots.allObjects.compactMap { $0 as? any LivePageSpot } }

    private func prefer(_ page: LivePageID) {
        tapped.removeAll { $0 == page }
        tapped.append(page)
        if tapped.count > 20 { tapped.removeFirst() }
    }

    private func look(after delay: Duration) {
        let due = ContinuousClock.now + delay
        // Scrolling asks at every frame: the look waits for the last of them.
        if delay == .zero, let nextAt, nextAt <= due { return }
        next?.cancel()
        nextAt = due
        next = Task { [weak self] in
            try? await Task.sleep(until: due, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            next = nil
            nextAt = nil
            look()
        }
    }

    private func look() {
        let all = all
        guard !all.contains(where: \.isMoving) else { return look(after: timing.rest) }
        let seen = all.compactMap { spot in spot.sight.map { (spot: spot, sight: $0) } }
        let room = seen.contains(where: \.sight.isWide) ? 2 : 1
        let isWarned = warnedAt.map { ContinuousClock.now - $0 < timing.restAfterWarning } ?? false

        // In order: tapped last, running and half in sight, nearest the middle. One spot for a page.
        let ordered = seen.sorted { rank($0.spot, $0.sight) < rank($1.spot, $1.sight) }
        var chosen: [LivePageID: any LivePageSpot] = [:]
        for (spot, _) in ordered {
            guard let page = spot.page, chosen[page] == nil, running[page]?.isFullScreen != true,
                  crashes[page, default: 0] <= Self.retries, !LivePageLayout.stopsByItself(page),
                  !isWarned || running[page] != nil || tapped.last == page,
                  chosen.count < room - running.values.filter(\.isFullScreen).count else { continue }
            chosen[page] = spot
        }

        for (page, task) in starting where chosen[page] == nil {
            task.cancel()
            starting[page] = nil
        }
        // Behind a lock nothing runs on, not even for a while.
        for (page, entry) in running where !entry.isFullScreen && chosen[page] == nil && isLocked(page) { end(page) }
        for (page, entry) in running where !entry.isFullScreen {
            if let spot = chosen[page] {
                entry.parkedSince = nil
                if entry.spot !== spot {
                    entry.spot?.rest()
                    entry.spot = spot
                }
                spot.show(entry.host)
            } else if entry.parkedSince == nil {
                entry.parkedSince = .now
            }
        }
        for (page, spot) in chosen where running[page] == nil && starting[page] == nil { start(page, in: spot) }
        makeRoom(room)
    }

    private func rank(_ spot: any LivePageSpot, _ sight: LivePageSight) -> CGFloat {
        guard let page = spot.page else { return .greatestFiniteMagnitude }
        if sight.shown > 0.3, let at = tapped.lastIndex(of: page) { return CGFloat(-10000 - at) }
        if sight.shown >= 0.5, isRunning(page, in: spot) { return -1000 + sight.distance / 1000 }
        return sight.distance
    }

    private func start(_ page: LivePageID, in spot: any LivePageSpot) {
        starting[page] = Task { [weak self, weak spot] in
            guard let spot else { return }
            do {
                let host = try await spot.makeHost()
                guard !Task.isCancelled, let self, running[page] == nil else { return host.end() }
                starting[page] = nil
                running[page] = Running(host, spot: spot)
                // What moved meanwhile decides again; the usual case shows it now.
                if spot.page == page, spot.sight != nil { spot.show(host) }
                look(after: timing.rest)
            } catch {
                guard !Task.isCancelled, let self else { return }
                starting[page] = nil
                spot.failed(error)
            }
        }
    }

    /// Ends pages nobody sees: those parked too long, and the longest parked beyond `room`.
    private func makeRoom(_ room: Int) {
        let now = ContinuousClock.now
        guard UIApplication.shared.applicationState != .background else { return }
        let parked = running.compactMap { page, entry in entry.parkedSince.map { (page: page, since: $0) } }.sorted { $0.since < $1.since }
        var over = running.count + starting.count - room
        for (page, since) in parked where over > 0 || now - since >= timing.parkedFor {
            end(page)
            over -= 1
        }
        if let first = running.values.compactMap(\.parkedSince).min(), nextAt == nil {
            look(after: max(.milliseconds(50), timing.parkedFor - (now - first)))
        }
    }

    private func end(_ page: LivePageID) {
        guard let entry = running.removeValue(forKey: page) else { return }
        entry.host.end()
        if !entry.isFullScreen { entry.spot?.rest() }
    }

    /// The person said yes to one page's question.
    func answered() {
        for spot in all { spot.answered() }
    }

    /// Ends every page. Those in sight start again, by what holds then.
    func stop() {
        for task in starting.values { task.cancel() }
        starting = [:]
        for (page, entry) in running {
            if entry.isFullScreen, let leave = entry.host.onFullScreen { Task { _ = await leave(false) } }
            end(page)
        }
        look(after: timing.rest)
    }

    private func memoryWarning() {
        warnedAt = .now
        tapped = []
        for task in starting.values { task.cancel() }
        starting = [:]
        for (page, entry) in running where !entry.isFullScreen { end(page) }
    }
}

extension LivePageCenter {
    /// For tests and the measuring screen.
    var runningPages: Set<LivePageID> { Set(running.keys) }
}
