import OSLog
import PiDeviceKit
import UIKit

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "DeviceCodemode")

/// What This iPhone's codemode scripts get, and what happens to them when the app leaves the foreground.
///
/// Leaving with a script running, the app asks for about 20 s of background time
/// (`beginBackgroundTask`). A script that ends within it ends normally. One still running then
/// stops with its session's runtime, as a kill would stop it (`PiDeviceSessionRuntime
/// .suspendCodemodeSessions`); back in the foreground the session reopens and resumes, and
/// pi-durable's codemode journal replays the nested calls that already ran instead of running
/// them again. Memory warnings stop running scripts with an error the model reads.
@MainActor
final class DeviceCodemodeLifecycle {
    /// Background time a running script keeps before its session stops.
    static let backgroundGrace: Duration = .seconds(20)

    /// 32 MiB of QuickJS heap per script on iPhone, 64 MiB on iPad and Mac; 30 s of compute and 300 s in all per script.
    static var limits: CodemodeLimits {
        let isPhone = DeviceHostIdentity.currentDeviceModel().localizedCaseInsensitiveContains("iphone")
        return CodemodeLimits(
            memoryLimitBytes: isPhone ? CodemodeLimits.phoneHeapBytes : CodemodeLimits.largeHeapBytes
        )
    }

    private let runtime: PiDeviceSessionRuntime
    private var observers: [NSObjectProtocol] = []
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var grace: Task<Void, Never>?

    init(runtime: PiDeviceSessionRuntime) {
        self.runtime = runtime
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.enteredBackground() }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.enteringForeground() }
            },
            center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
                CodemodeAdmission.abortAll(.memoryPressure)
            },
        ]
    }

    /// The host shut down: no more lifecycle handling.
    func stop() {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        grace?.cancel()
        grace = nil
        endBackgroundTask()
    }

    private func enteredBackground() {
        guard CodemodeAdmission.running > 0, grace == nil else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Codemode script") { [weak self] in
            // The system's own deadline came first: end the background task synchronously, then tear down.
            MainActor.assumeIsolated {
                self?.endBackgroundTask()
                self?.suspendNow()
            }
        }
        grace = Task { [weak self] in
            let deadline = ContinuousClock.now + Self.backgroundGrace
            while CodemodeAdmission.running > 0, ContinuousClock.now < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard !Task.isCancelled else { return }
            await self?.suspend()
        }
    }

    private func suspendNow() {
        grace?.cancel()
        grace = Task { [weak self] in await self?.suspend() }
    }

    private func suspend() async {
        if CodemodeAdmission.running > 0 {
            let stopped = await runtime.suspendCodemodeSessions()
            logger.info("Stopped \(stopped, privacy: .public) session(s) running codemode for the background")
        }
        grace = nil
        endBackgroundTask()
    }

    private func enteringForeground() {
        grace?.cancel()
        grace = nil
        endBackgroundTask()
        Task { [runtime] in await runtime.resumeSuspendedSessions() }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
