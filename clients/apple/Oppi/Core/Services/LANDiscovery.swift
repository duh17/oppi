import Foundation
import OSLog
import Synchronization

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "LANDiscovery")

/// Discovers oppi servers on the local network via Bonjour (`_oppi._tcp`).
///
/// Uses `NetServiceBrowser` for discovery and `NetService` resolve for TXT
/// record retrieval. NWBrowser has a known issue where TXT records arrive
/// as `.none` metadata for `dns-sd -R` registrations — NetService handles
/// this correctly. The NetService objects run on their own thread
/// (`BonjourBrowse`); this side keeps the endpoints and their waiters.
@MainActor @Observable
final class LANDiscovery {
    typealias UpdateHandler = ([LANDiscoveredEndpoint]) -> Void

    private(set) var endpoints: [LANDiscoveredEndpoint] = []

    var onUpdate: UpdateHandler?

    @ObservationIgnored private var browse: BonjourBrowse?
    private(set) var browseStartedAt: ContinuousClock.Instant?
    private var waiters: [UUID: (select: UpdateSelection, continuation: CheckedContinuation<LANDiscoveredEndpoint?, Never>)] = [:]
    typealias UpdateSelection = @MainActor ([LANDiscoveredEndpoint]) -> LANDiscoveredEndpoint?

    /// Event-driven first-result wait; the deadline also owns cancellation.
    func waitForEndpoint(
        deadline: APIClient.BootstrapDeadline,
        select: @escaping UpdateSelection
    ) async -> LANDiscoveredEndpoint? {
        if let endpoint = select(endpoints) { return endpoint }
        let id = UUID()
        let expiry = Task { @MainActor [weak self] in
            do { try await deadline.waitForExpiry() } catch { return }
            self?.finishWaiter(id, endpoint: nil)
        }
        defer { expiry.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                } else {
                    waiters[id] = (select, continuation)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finishWaiter(id, endpoint: nil) }
        }
    }

    private func finishWaiter(_ id: UUID, endpoint: LANDiscoveredEndpoint?) {
        waiters.removeValue(forKey: id)?.continuation.resume(returning: endpoint)
    }

    /// Tests that inject endpoints via `publishForTesting` pass `false` so a real
    /// Bonjour browser on the host network cannot replace the synthetic list.
    private let browsesBonjour: Bool

    init(browsesBonjour: Bool = true) {
        self.browsesBonjour = browsesBonjour
    }

    /// A discovery dropped while browsing stops its browse on the Bonjour thread.
    isolated deinit {
        browse?.stop()
    }

    func start() {
        guard browse == nil else { return }
        browseStartedAt = .now
        guard browsesBonjour else { return }

        let browse = BonjourBrowse()
        self.browse = browse
        browse.start { [weak self, weak browse] next in
            // The main queue keeps the lists in order; a stopped browse's late list is dropped.
            DispatchQueue.main.async { [weak self, weak browse] in
                MainActor.assumeIsolated {
                    guard let self, let browse, self.browse === browse else { return }
                    self.publish(next)
                }
            }
        }
    }

    func stop() {
        browse?.stop()
        browse = nil
        publish([])
        for id in Array(waiters.keys) { finishWaiter(id, endpoint: nil) }
    }

    private func publish(_ next: [LANDiscoveredEndpoint]) {
        guard next != endpoints else { return }
        endpoints = next
        logger.debug("LAN endpoints changed: count=\(next.count)")
        onUpdate?(next)
        reevaluateWaiters()
    }

    func reevaluateWaiters() {
        for (id, waiter) in waiters {
            if let endpoint = waiter.select(endpoints) { finishWaiter(id, endpoint: endpoint) }
        }
    }

    #if DEBUG
    func publishForTesting(_ endpoints: [LANDiscoveredEndpoint]) { publish(endpoints) }
    #endif

    // MARK: - Parsing

    nonisolated static func endpoint(fromTXTRecord txt: [String: String]) -> LANDiscoveredEndpoint? {
        guard let sid = txt["sid"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sid.isEmpty,
              let host = txt["ip"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty,
              let rawPort = txt["p"],
              let port = Int(rawPort),
              (1...65_535).contains(port) else {
            return nil
        }

        let tfp = txt["tfp"]?.trimmingCharacters(in: .whitespacesAndNewlines)

        return LANDiscoveredEndpoint(
            host: host,
            port: port,
            serverFingerprintPrefix: sid,
            tlsCertFingerprintPrefix: tfp?.isEmpty == true ? nil : tfp
        )
    }

    nonisolated static func parseTXTRecordData(_ data: Data) -> [String: String] {
        let rawMap = NetService.dictionary(fromTXTRecord: data)
        var map: [String: String] = [:]
        map.reserveCapacity(rawMap.count)

        for (key, value) in rawMap {
            guard let text = String(data: value, encoding: .utf8) else {
                continue
            }
            map[key] = text
        }

        return map
    }
}

// MARK: - Bonjour thread

/// The NetService half of `LANDiscovery`, used only on `BonjourThread`. Each NetService call
/// (search, resolve, TXT monitoring) waits on mDNSResponder, about half a second per call on
/// a simulator, and reports on the run loop of the thread that made it. On the main thread
/// every server found froze the UI for about a second.
private final class BonjourBrowse: NSObject, @unchecked Sendable {
    typealias ChangeHandler = @Sendable ([LANDiscoveredEndpoint]) -> Void

    private var browser: NetServiceBrowser?
    private var services: [NetService] = []
    private var onChange: ChangeHandler?

    func start(onChange: @escaping ChangeHandler) {
        BonjourThread.shared.perform { [self] in
            self.onChange = onChange
            let browser = NetServiceBrowser()
            browser.delegate = self
            self.browser = browser
            logger.info("Starting NetServiceBrowser for _oppi._tcp")
            browser.searchForServices(ofType: "_oppi._tcp.", inDomain: "local.")
        }
    }

    func stop() {
        BonjourThread.shared.perform { [self] in
            onChange = nil
            browser?.stop()
            browser = nil
            for service in services {
                service.stop()
            }
            services.removeAll()
        }
    }

    /// Rebuild the endpoint list from all resolved services.
    private func rebuildEndpoints() {
        var deduped: [String: LANDiscoveredEndpoint] = [:]

        for service in services {
            guard let txtData = service.txtRecordData() else { continue }
            let txt = LANDiscovery.parseTXTRecordData(txtData)
            guard let endpoint = LANDiscovery.endpoint(fromTXTRecord: txt) else { continue }
            deduped[endpoint.serverFingerprintPrefix] = endpoint
        }

        let next = deduped.values.sorted {
            if $0.serverFingerprintPrefix == $1.serverFingerprintPrefix {
                return $0.host < $1.host
            }
            return $0.serverFingerprintPrefix < $1.serverFingerprintPrefix
        }

        onChange?(next)
    }
}

// MARK: - NetServiceBrowserDelegate

extension BonjourBrowse: NetServiceBrowserDelegate {
    func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didFind service: NetService,
        moreComing: Bool
    ) {
        guard browser === self.browser else { return }
        logger.debug("Service found: \(service.name, privacy: .public)")

        service.delegate = self
        services.append(service)
        service.resolve(withTimeout: 5.0)
        service.startMonitoring()
    }

    func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didRemove service: NetService,
        moreComing: Bool
    ) {
        logger.debug("Service removed: \(service.name, privacy: .public)")
        service.stop()
        services.removeAll { $0 == service }
        rebuildEndpoints()
    }

    func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didNotSearch errorDict: [String: NSNumber]
    ) {
        let code = errorDict[NetService.errorCode]?.intValue ?? -1
        logger.error("Search failed with code \(code)")
    }

    func netServiceBrowserDidStopSearch(_ browser: NetServiceBrowser) {
        logger.info("Search stopped")
    }
}

// MARK: - NetServiceDelegate

extension BonjourBrowse: NetServiceDelegate {
    func netServiceDidResolveAddress(_ sender: NetService) {
        guard sender.txtRecordData() != nil else {
            logger.warning("Resolved but no TXT data: \(sender.name, privacy: .public)")
            return
        }
        logger.debug("Service resolved: \(sender.name, privacy: .public) host=\(sender.hostName ?? "nil", privacy: .public)")
        rebuildEndpoints()
    }

    func netService(
        _ sender: NetService,
        didNotResolve errorDict: [String: NSNumber]
    ) {
        let code = errorDict[NetService.errorCode]?.intValue ?? -1
        logger.error("Resolve failed for \(sender.name, privacy: .public) code=\(code)")
    }

    func netService(
        _ sender: NetService,
        didUpdateTXTRecord data: Data
    ) {
        logger.debug("TXT record updated: \(sender.name, privacy: .public)")
        rebuildEndpoints()
    }
}

/// One thread whose run loop carries every Bonjour browse in the process.
private final class BonjourThread: Sendable {
    static let shared = BonjourThread()

    /// CFRunLoop's perform and wake-up calls are safe from any thread.
    private struct RunLoopHandle: @unchecked Sendable {
        let runLoop: CFRunLoop
    }

    private struct State {
        var handle: RunLoopHandle?
        /// Work asked for before the thread reached its run loop, in order.
        var pending: [@Sendable () -> Void] = []
    }

    private let state = Mutex(State())

    private init() {
        let thread = Thread { [self] in run() }
        thread.name = "LANDiscovery.Bonjour"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Runs `work` on the Bonjour thread, after the work asked for before it.
    func perform(_ work: @escaping @Sendable () -> Void) {
        let handle = state.withLock { state -> RunLoopHandle? in
            if state.handle == nil { state.pending.append(work) }
            return state.handle
        }
        guard let runLoop = handle?.runLoop else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue, work)
        CFRunLoopWakeUp(runLoop)
    }

    private func run() {
        // The port keeps the run loop waiting while no browse is scheduled on it.
        RunLoop.current.add(NSMachPort(), forMode: .default)
        let pending = state.withLock { state in
            state.handle = RunLoopHandle(runLoop: CFRunLoopGetCurrent())
            defer { state.pending.removeAll() }
            return state.pending
        }
        for work in pending { work() }
        while true {
            _ = RunLoop.current.run(mode: .default, before: .distantFuture)
        }
    }
}
