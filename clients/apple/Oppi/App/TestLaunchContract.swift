#if DEBUG
import Foundation
import UIKit

/// The one launch contract UI and E2E tests use to start from known state
/// (`dev/testing/README.md`, "UI and E2E launch state"). The test harness only
/// passes launch arguments; the app clears its own state, so a harness never
/// writes defaults into a simulator slot and a stale slot cannot leak into a run.
///
/// - `-dev.chenda.Oppi.test.resetToken <token>`: when the token differs from the
///   last one this app applied, clear the app's persistent defaults and its
///   draft stores, and pin What's New as seen for this build. The same token on
///   a later launch (a relaunch of the same test app) keeps everything.
/// - `-dev.chenda.Oppi.test.animations NO`: UIKit animations off for the launch.
/// - `OPPI_TEST_REUSE_LAUNCH=1` (launch environment): a debug harness or
///   preview keeps running across tests. The test posts the Darwin notification
///   `dev.chenda.Oppi.test.reset` with a generation in its state; the app runs
///   the reset again in process, rebuilds the harness root, and publishes the
///   generation as `harness.reset.generation` (`HarnessLaunchReset`).
///
/// These keys are repeated in `QAVerificationSupport/OppiTestLaunch.swift`.
enum TestLaunchContract {
    static let resetTokenKey = "\(AppIdentifiers.subsystem).test.resetToken"
    static let animationsKey = "\(AppIdentifiers.subsystem).test.animations"
    static let appliedTokenKey = "\(AppIdentifiers.subsystem).test.appliedResetToken"

    /// Pooled simulators stay booted across runs and keep whatever hardware
    /// orientation an earlier UI/E2E run left in `backboardd` (even when a
    /// cancelled gate kills the run before teardown). Hosted unit tests
    /// (`XCTestConfigurationFilePath` is only set in the app process for unit
    /// test bundles, never for XCUITest targets) expect a portrait phone scene
    /// with zero horizontal safe-area insets, so pin the host to portrait.
    static func supportedInterfaceOrientations(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> UIInterfaceOrientationMask {
        isHostedUnitTest(environment: environment) ? .portrait : .all
    }

    /// True in the app process of a hosted unit-test run.
    static func isHostedUnitTest(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment["XCTestConfigurationFilePath"] != nil
    }

    /// Hosted unit tests really play media through this app, and a simulator sends its
    /// audio to the Mac's default output; no simulator setting reroutes it. In such a
    /// run every player and engine the app owns plays at zero output gain, set where it
    /// is built, past the volume and mute state the app manages and tests read.
    static let silencesAudioOutput = isHostedUnitTest()

    /// First thing at launch, before any store reads defaults or any scene mounts.
    @MainActor
    static func applyAtLaunch(defaults: UserDefaults = .standard) {
        let state = persistentState(defaults: defaults)
        applyReset(
            token: defaults.string(forKey: resetTokenKey),
            tokenStore: defaults,
            cleared: state.cleared,
            directories: state.directories
        )
        if defaults.object(forKey: animationsKey) != nil, !defaults.bool(forKey: animationsKey) {
            UIView.setAnimationsEnabled(false)
        }
    }

    /// The same reset, run again inside a live process for a launch the test
    /// reuses across tests (`HarnessLaunchReset`): each `generation` is a new
    /// token, so the contract clears what the earlier test left. Nothing
    /// here writes defaults except the contract's own bookkeeping.
    @MainActor
    static func applyInProcessReset(generation: UInt64, defaults: UserDefaults = .standard) {
        // Only a launch that carries a reset token has the contract to repeat.
        guard let launchToken = defaults.string(forKey: resetTokenKey) else { return }
        let state = persistentState(defaults: defaults)
        applyReset(
            token: "\(launchToken)#reuse\(generation)",
            tokenStore: defaults,
            cleared: state.cleared,
            directories: state.directories
        )
    }

    @MainActor
    private static func persistentState(
        defaults: UserDefaults
    ) -> (cleared: [(defaults: UserDefaults, domain: String)], directories: [URL]) {
        (
            cleared: [
                (defaults, AppIdentifiers.subsystem),
                (SharedConstants.sharedDefaults, SharedConstants.appGroupIdentifier),
            ],
            directories: [
                ComposerDraftStore.intentSessionPromptFileURL().deletingLastPathComponent(),
                WorkspaceFileDraftStore.shared.directory,
                PluginScreenKeptForm.fileURL,
            ]
        )
    }

    /// Clears each `cleared` persistent domain through its own `UserDefaults`
    /// (the app group's suite is its own store, not a domain of `.standard`) and
    /// every directory once per `token`, then records the token in `tokenStore`.
    /// A nil token is a normal launch and changes nothing.
    static func applyReset(
        token: String?,
        tokenStore: UserDefaults,
        cleared: [(defaults: UserDefaults, domain: String)],
        directories: [URL],
        fileManager: FileManager = .default
    ) {
        guard let token, !token.isEmpty, tokenStore.string(forKey: appliedTokenKey) != token else { return }
        for (defaults, domain) in cleared {
            defaults.removePersistentDomain(forName: domain)
        }
        for directory in directories {
            try? fileManager.removeItem(at: directory)
        }
        WhatsNewManager.markSeen(in: tokenStore)
        tokenStore.set(token, forKey: appliedTokenKey)
    }
}
#endif
